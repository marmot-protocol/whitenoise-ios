import AVFoundation
import SwiftUI
import UIKit
import MarmotKit
import Contacts
import CoreLocation
import UniformTypeIdentifiers

enum TimelineBottom {
    static let pinnedThreshold: CGFloat = 44

    static func isPinned(bottomY: CGFloat, viewportBottomY: CGFloat) -> Bool {
        bottomY <= viewportBottomY + pinnedThreshold
    }

    static func distanceToBottom(
        contentHeight: CGFloat,
        visibleBottomY: CGFloat,
        bottomContentInset: CGFloat = 0
    ) -> CGFloat {
        max(0, contentHeight + bottomContentInset - visibleBottomY)
    }

    static func shouldShowScrollToBottomButton(distanceToBottom: CGFloat) -> Bool {
        distanceToBottom > pinnedThreshold
    }

    static func pinnedStateAfterScrollButtonTap(currentIsPinned: Bool) -> Bool {
        true
    }

    /// The button is a position affordance, so unloaded newer rows only
    /// justify it while the viewport is not already sitting at the tail. A
    /// forward edge left open by a bounded refresh must not strand the button
    /// on a bottomed-out timeline.
    /// Read tail state only when it affects visibility, so leaving the
    /// bottom of a fully loaded window doesn't invalidate the timeline.
    static func shouldShowScrollToBottomControl(
        userMovedAwayFromBottom: Bool,
        hasMoreAfter: Bool,
        isAtBottom: @autoclosure () -> Bool
    ) -> Bool {
        userMovedAwayFromBottom || (hasMoreAfter && !isAtBottom())
    }

    /// Sending is an unambiguous intent to be at the tail, so it clears a
    /// moved-away viewport whatever keyboard growth, a media strip, or an
    /// earlier scroll left behind. Both the send's follow-up scroll and its
    /// read-mark are gated on this flag being clear.
    static func movedAwayFromBottomAfterOwnSend(previous: Bool) -> Bool {
        false
    }

    /// The scroll-to-bottom button lands on the conversation tail, not on the
    /// loaded window's tail, so it drains forward pages — bounded, because a
    /// page that reports more history without advancing would otherwise spin.
    static let maximumScrollToBottomPageDrains = 20

    static func shouldDrainNewerPage(hasMoreAfter: Bool, drainedPages: Int) -> Bool {
        hasMoreAfter && drainedPages < maximumScrollToBottomPageDrains
    }

    static func overscrollPastBottom(
        contentHeight: CGFloat,
        visibleBottomY: CGFloat,
        bottomContentInset: CGFloat = 0
    ) -> CGFloat {
        max(0, visibleBottomY - (contentHeight + bottomContentInset))
    }

    static func userMovedAwayState(
        previous: Bool,
        viewportIsPinned: Bool,
        isUserScrolling: Bool,
        hasMoreAfter: Bool = false
    ) -> Bool {
        if viewportIsPinned, !hasMoreAfter { return false }
        if isUserScrolling { return true }
        return previous
    }
}

enum TimelineTailVisibility {
    static func isTailOnScreen(
        visibleTargetIDs: Set<String>,
        bottomSentinelID: String,
        hasMoreAfter: Bool
    ) -> Bool {
        !hasMoreAfter && visibleTargetIDs.contains(bottomSentinelID)
    }
}

struct TimelineBottomViewport: Equatable {
    let contentHeight: CGFloat
    let visibleBottomY: CGFloat
    let bottomContentInset: CGFloat

    var distanceToBottom: CGFloat {
        TimelineBottom.distanceToBottom(
            contentHeight: contentHeight,
            visibleBottomY: visibleBottomY,
            bottomContentInset: bottomContentInset
        )
    }

    var overscrollPastBottom: CGFloat {
        TimelineBottom.overscrollPastBottom(
            contentHeight: contentHeight,
            visibleBottomY: visibleBottomY,
            bottomContentInset: bottomContentInset
        )
    }

    var shouldShowScrollToBottomButton: Bool {
        TimelineBottom.shouldShowScrollToBottomButton(distanceToBottom: distanceToBottom)
    }

    var isPinned: Bool {
        !shouldShowScrollToBottomButton
    }

}

enum TimelineBottomScrollReason: Equatable {
    case timelineChange
    case layoutChange
    case buttonTap
    /// The user's own send. User-initiated so it wins coalescing against
    /// automatic follow-ups and is exempt from initial-position suppression,
    /// the same way a scroll-to-bottom tap is.
    case send

    var isUserInitiated: Bool {
        self == .buttonTap || self == .send
    }

}

enum TimelineInitialTargetScrollPolicy {
    static func isPositioning(hasPositionIntent: Bool, didFinishPositioning: Bool) -> Bool {
        hasPositionIntent && !didFinishPositioning
    }

    static func shouldSuppressBottomScroll(
        hasPositionIntent: Bool,
        didFinishPositioning: Bool,
        reason: TimelineBottomScrollReason
    ) -> Bool {
        isPositioning(
            hasPositionIntent: hasPositionIntent,
            didFinishPositioning: didFinishPositioning
        ) && !reason.isUserInitiated
    }

    /// A lazy timeline does not report its scroll targets again after a
    /// layout-only change, so a visible row and the measured tail are equal
    /// evidence that a target is on screen.
    static func onScreenTargetIDs(
        scrollTargetIDs: Set<String>,
        visibleRowKeys: Set<String>,
        isMeasuredTail: Bool,
        bottomSentinelID: String
    ) -> Set<String> {
        var ids = scrollTargetIDs.union(visibleRowKeys)
        if isMeasuredTail { ids.insert(bottomSentinelID) }
        return ids
    }

    static func shouldSettle(
        target: TimelineInitialPositionTarget?,
        visibleTargetIDs: Set<String>,
        didApplyRequestedPosition: Bool
    ) -> Bool {
        guard didApplyRequestedPosition, let target else { return false }
        switch target {
        case .item(let id, _), .latest(let id):
            return visibleTargetIDs.contains(id)
        }
    }

    /// A window replacement can drop the row the opening scroll aims at.
    /// Scrolling to a missing row does nothing, so nothing would ever settle.
    static func isTargetInTimeline(
        _ target: TimelineInitialPositionTarget,
        timelineIDs: some Sequence<String>
    ) -> Bool {
        switch target {
        case .latest: true
        case .item(let id, _): timelineIDs.contains(id)
        }
    }

    /// Restoring the reader's place across a window replacement moves the
    /// offset away from the opening scroll's target. Before the opening
    /// position settles there is no place to keep; the opening scroll re-aims.
    static func restoresPlaceAcrossWindowReplacement(
        isFollowingLatest: Bool,
        didFinishPositioning: Bool
    ) -> Bool {
        !isFollowingLatest && didFinishPositioning
    }

    /// How long the opening scroll may go without re-aiming or settling before
    /// the timeline is shown where it is. Every re-aim restarts it, so it only
    /// fires once the scroll callbacks have stopped arriving.
    static let unsettledRevealDelay: Duration = .seconds(1)

    /// Settling reveals the timeline. A viewport left below the end of the
    /// content (rows above it measured shorter while positioning) still shows
    /// the bottom sentinel, so it settles there and must be brought back.
    static func shouldReturnFromOverscrollOnSettle(
        overscrollPastBottom: CGFloat,
        isUserScrolling: Bool
    ) -> Bool {
        overscrollPastBottom > TimelineBottomScrollCoordinator.overscrollTolerance && !isUserScrolling
    }

}

struct TimelineBottomScrollRequest: Equatable {
    let animated: Bool
    let reason: TimelineBottomScrollReason
    let targetID: String?

    func coalesced(with next: TimelineBottomScrollRequest) -> TimelineBottomScrollRequest {
        if next.reason.isUserInitiated {
            return next
        }
        if reason.isUserInitiated {
            return self
        }
        return TimelineBottomScrollRequest(
            animated: animated && next.animated,
            reason: next.reason,
            targetID: next.targetID ?? targetID
        )
    }
}

enum TimelineBottomScrollCoordinator {
    static func isUserDriven(_ phase: ScrollPhase) -> Bool {
        switch phase {
        case .tracking, .interacting, .decelerating: true
        case .idle, .animating: false
        }
    }

    static func coalesced(
        _ current: TimelineBottomScrollRequest?,
        with next: TimelineBottomScrollRequest
    ) -> TimelineBottomScrollRequest {
        guard let current else { return next }
        return current.coalesced(with: next)
    }

    static func shouldSkipTimelineChangeScroll(
        lastAutomaticTargetID: String?,
        nextTargetID: String?
    ) -> Bool {
        guard let nextTargetID else { return false }
        return nextTargetID == lastAutomaticTargetID
    }

    static func shouldExecute(
        reason: TimelineBottomScrollReason,
        isUserScrolling: Bool,
        userMovedAwayFromBottom: Bool = false,
        hasMoreAfter: Bool = false,
        isPaging: Bool = false
    ) -> Bool {
        if reason.isUserInitiated { return true }
        return !isUserScrolling && !userMovedAwayFromBottom && !hasMoreAfter && !isPaging
    }

    static func sizeChangeAnchor(
        didFinishInitialPositioning: Bool,
        userMovedAwayFromBottom: Bool,
        isUserScrolling: Bool,
        hasMoreAfter: Bool,
        isPaging: Bool
    ) -> UnitPoint? {
        didFinishInitialPositioning && shouldExecute(
            reason: .layoutChange, isUserScrolling: isUserScrolling,
            userMovedAwayFromBottom: userMovedAwayFromBottom,
            hasMoreAfter: hasMoreAfter, isPaging: isPaging
        ) ? .bottom : nil
    }

    /// Sub-point drift from rounding is not overscroll.
    static let overscrollTolerance: CGFloat = 1

    /// A window that drops its oldest row as a new one lands shrinks the
    /// content above the viewport, and the size-change anchor can push a
    /// keyboard-inset viewport further past the end. A pinned viewport resting
    /// below the content is never what the reader chose, so return it.
    static func shouldReturnFromOverscroll(
        overscrollPastBottom: CGFloat,
        didFinishInitialPositioning: Bool,
        userMovedAwayFromBottom: Bool,
        isUserScrolling: Bool,
        hasMoreAfter: Bool,
        isPaging: Bool
    ) -> Bool {
        overscrollPastBottom > overscrollTolerance && sizeChangeAnchor(
            didFinishInitialPositioning: didFinishInitialPositioning,
            userMovedAwayFromBottom: userMovedAwayFromBottom,
            isUserScrolling: isUserScrolling,
            hasMoreAfter: hasMoreAfter,
            isPaging: isPaging
        ) != nil
    }

    static func shouldFollowLayoutChange(
        didFinishInitialPositioning: Bool,
        userMovedAwayFromBottom: Bool,
        isUserScrolling: Bool
    ) -> Bool {
        didFinishInitialPositioning
            && !userMovedAwayFromBottom
            && !isUserScrolling
    }
}

private struct ConversationRuntimeStartToken: Equatable {
    let accountRef: String?
    let runtimeGeneration: Int
    let isRuntimeWarmingUp: Bool
}

private struct ConversationDraftLoadToken: Equatable {
    let accountRef: String?
    let groupIdHex: String
    let isViewModelReady: Bool
    /// A notification tap can open the conversation while the runtime is still
    /// resuming; the draft load waits for it rather than failing.
    let runtimeGeneration: Int
    let isRuntimeReady: Bool
    /// Restoration waits for a message edit to end so it never replaces edit text.
    let isEditingMessage: Bool
}

struct ConversationSendPayload {
    let viewModel: ConversationViewModel
    let text: String
    let attachments: [MediaDraftAttachment]
}

enum ConversationSendPreparation {
    static func prepare(
        draft: inout String,
        mediaDrafts: inout [MediaDraftAttachment],
        viewModel: ConversationViewModel?
    ) -> ConversationSendPayload? {
        guard let viewModel else { return nil }
        let text = viewModel.consumeComposerText(draft) ?? ""
        let attachments = mediaDrafts
        guard !attachments.isEmpty || !text.isEmpty else {
            return nil
        }
        draft = ""
        mediaDrafts = []
        return ConversationSendPayload(viewModel: viewModel, text: text, attachments: attachments)
    }

    /// Rejects canonical outbound text (after mention expansion) over the
    /// protocol's max length before anything leaves the composer (#1276).
    static func textRejection(forOutgoing outgoing: String?) -> OutgoingSendSizeRejection? {
        guard let outgoing, !OutgoingSendSizePolicy.admitsText(outgoing) else { return nil }
        return .text
    }

    static func removeOversizedAttachments(from mediaDrafts: inout [MediaDraftAttachment]) -> OutgoingSendSizeRejection? {
        let oversized = OutgoingSendSizePolicy.oversizedAttachmentIDs(in: mediaDrafts)
        guard !oversized.isEmpty else { return nil }
        mediaDrafts.removeAll { oversized.contains($0.id) }
        return .attachments(oversized)
    }

    static func draftRejection(for error: Error, attachments: [MediaDraftAttachment]) -> OutgoingSendSizeRejection? {
        OutgoingSendSizePolicy.rejection(
            for: error,
            phase: attachments.isEmpty ? .admission : .upload(candidates: attachments)
        )
    }
}

enum TimelineInitialScroll {
    static func shouldStartAtBottom(hasItems: Bool, didPerformInitialScroll: Bool) -> Bool {
        destination(
            hasItems: hasItems,
            didPerformInitialScroll: didPerformInitialScroll,
            targetMessageIdHex: nil,
            targetItemId: nil,
            latestItemId: "latest",
            unreadMessageIdHex: nil
        ) == .target(.latest(id: "latest"))
    }

    static func destination(
        hasItems: Bool,
        didPerformInitialScroll: Bool,
        targetMessageIdHex: String?,
        targetItemId: String?,
        latestItemId: String?,
        unreadMessageIdHex: String?
    ) -> TimelineInitialDestination {
        guard hasItems, !didPerformInitialScroll else { return .none }
        if targetMessageIdHex?.isEmpty == false {
            guard let targetItemId, !targetItemId.isEmpty else { return .none }
            let anchor: TimelineInitialPositionAnchor =
                targetMessageIdHex == unreadMessageIdHex ? .top : .center
            return .target(.item(id: targetItemId, anchor: anchor))
        }
        guard let latestItemId, !latestItemId.isEmpty else { return .none }
        return .target(.latest(id: latestItemId))
    }

    static func shouldConcealContent(
        hasItems: Bool,
        didFinishInitialPositioning: Bool
    ) -> Bool {
        hasItems && !didFinishInitialPositioning
    }

}

enum TimelineInitialDestination: Equatable {
    case none
    case target(TimelineInitialPositionTarget)
}

enum TimelineInitialPositionTarget: Equatable {
    case item(id: String, anchor: TimelineInitialPositionAnchor)
    case latest(id: String)

    var isBottom: Bool {
        if case .latest = self {
            return true
        }
        return false
    }
}

enum TimelineInitialPositionAnchor: Equatable {
    case top
    case center

    var unitPoint: UnitPoint {
        switch self {
        case .top: .top
        case .center: .center
        }
    }
}

enum TimelineInitialTargetResolution: Equatable {
    case ready
    case loadOlder
    case waitForPagination
    case fallbackToBottom
}

enum TimelineInitialTargetPolicy {
    /// Backward pages the hunt for a deep-link/unread target may fetch before
    /// giving up. The timeline stays concealed while it hunts, so an aged-out
    /// target must not walk the whole conversation.
    static let maximumHistoryPages = 8

    static func resolve(
        targetMessageIdHex: String?,
        targetItemId: String?,
        hasMoreBefore: Bool,
        canLoadOlder: Bool,
        loadedHistoryPages: Int = 0,
        historyPageBudget: Int = maximumHistoryPages
    ) -> TimelineInitialTargetResolution {
        guard targetMessageIdHex?.isEmpty == false else { return .ready }
        if targetItemId?.isEmpty == false { return .ready }
        guard hasMoreBefore, loadedHistoryPages < historyPageBudget else { return .fallbackToBottom }
        return canLoadOlder ? .loadOlder : .waitForPagination
    }
}

enum TimelineViewportVisibility {
    static let minimumVisibleFraction = 0.001
}

enum TimelineUnreadDivider {
    /// The divider marks where to resume reading, so it earns its place only
    /// when the first unread row needs scrolling to reach. A row already on
    /// screen at the settled initial position needs no marker. Navigating to
    /// the divider itself is the exception: that target was requested.
    static func shouldSuppressForVisibleFirstUnread(
        firstUnreadRowKey: String?,
        visibleRowKeys: Set<String>,
        didScrollToUnreadTarget: Bool
    ) -> Bool {
        guard !didScrollToUnreadTarget, let firstUnreadRowKey else { return false }
        return visibleRowKeys.contains(firstUnreadRowKey)
    }

    static func shouldShow(
        before item: TimelineItem,
        firstUnreadMessageIdHex: String?
    ) -> Bool {
        guard let firstUnreadMessageIdHex,
              !firstUnreadMessageIdHex.isEmpty,
              case .message(let record, _) = item.kind
        else { return false }
        return record.messageIdHex == firstUnreadMessageIdHex
    }
}

enum ReplyPreviewLayout {
    enum CloseAlignment {
        case trailing

        var swiftUI: Alignment {
            switch self {
            case .trailing: .trailing
            }
        }
    }

    static let leadingContentInset: CGFloat = 14
    static let closeTrailingInset = leadingContentInset
    static let contentTopInset: CGFloat = 5
    static let contentBottomInset = contentTopInset
    static let closeHitSize: CGFloat = 44
    static let closeIconSize: CGFloat = 20
    static let closeAlignment: CloseAlignment = .trailing
    static let outerHorizontalInset: CGFloat = 10
    static let outerTopInset: CGFloat = 2
    static let outerBottomInset: CGFloat = 2
}

nonisolated struct ConversationChromePresentation: Equatable {
    let title: String
    let subtitle: String?

    static func initial(
        chat: AppGroupRecordFfi,
        initialTitle: String?,
        initialMemberCount: Int?
    ) -> ConversationChromePresentation {
        let sanitizedName = ContentSanitizer.groupName(initialTitle)
            ?? ContentSanitizer.groupName(chat.name)
        // A DM (unnamed 2-person) shows just the contact's name — no member
        // count — so don't flash one in the pre-roster initial chrome either.
        // Detect it from the group's own name, not the rendered title: a DM's
        // title hint is the contact's display name, which would otherwise read
        // as a named group. Mirrors `GroupDisplay.isDirectMessage`.
        let isDirectMessage = ContentSanitizer.groupName(chat.name) == nil && initialMemberCount == 2
        return ConversationChromePresentation(
            title: sanitizedName ?? IdentityFormatter.short(chat.groupIdHex),
            subtitle: isDirectMessage ? nil : initialMemberCount.flatMap(memberSubtitle)
        )
    }

    static func memberSubtitle(for memberCount: Int) -> String? {
        if memberCount == 0 { return L10n.string("Just you") }
        return L10n.plural("%lld members", Int64(memberCount))
    }
}

/// What the conversation header's secondary line shows. While the runtime is
/// (re)starting after a background suspension, live reads are briefly blocked,
/// so the header surfaces a transient "Connecting…" status in place of the
/// static member subtitle rather than letting the screen look frozen.
enum ConversationHeaderSecondary: Equatable {
    case connecting
    case retention(UInt64, subtitle: String?)
    case subtitle(String?)

    static func resolve(
        isRuntimeWarmingUp: Bool,
        subtitle: String?,
        retentionSeconds: UInt64 = 0
    ) -> ConversationHeaderSecondary {
        if isRuntimeWarmingUp { return .connecting }
        if retentionSeconds > 0 { return .retention(retentionSeconds, subtitle: subtitle) }
        return .subtitle(subtitle)
    }
}

/// What the timeline area shows while it holds no rows. The `connecting` state
/// distinguishes local runtime hydration after a background resume from a brief
/// steady-state local read. Relay catch-up continues independently after this
/// state clears.
enum ConversationEmptyState: Equatable {
    case error
    case connecting
    case loading
    case empty

    static func resolve(hasError: Bool, isLoading: Bool, isRuntimeWarmingUp: Bool) -> ConversationEmptyState {
        if hasError { return .error }
        if isLoading { return isRuntimeWarmingUp ? .connecting : .loading }
        return .empty
    }
}

nonisolated enum EmptyGroupConversationPresentation {
    static func canInvite(
        isSelfMember: Bool,
        isSelfAdmin: Bool,
        membersLoaded: Bool,
        memberCount: Int,
        onlyMemberIsSelf: Bool
    ) -> Bool {
        isSelfMember && isSelfAdmin && membersLoaded && memberCount == 1 && onlyMemberIsSelf
    }
}

enum ConversationInvitePresentation {
    static func hasMessage(in timeline: [TimelineItem]) -> Bool {
        timeline.contains { item in
            if case .message = item.kind { return true }
            return false
        }
    }

    static func shouldShowCenteredPrompt(
        isPending: Bool,
        hasError: Bool,
        isLoading: Bool,
        timeline: [TimelineItem]
    ) -> Bool {
        isPending
            && !hasError
            && !isLoading
            && !hasMessage(in: timeline)
    }

    /// Shared by the conversation invite prompt and the chat-list invite
    /// preview so both resolve and name the inviter the same way.
    nonisolated static func normalizedInviterAccountId(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !value.isEmpty
        else { return nil }
        return value
    }

    static func invitationText(inviterName: String?) -> String {
        let name = ContentSanitizer.displayName(inviterName) ?? L10n.string("Someone")
        return L10n.formatted("%@ has invited you to a secure chat", name)
    }

    /// MDK treats a decline as leaving, so an admin invitee steps down first,
    /// and the only admin can't.
    static func declinePlan(requiresStepDown: Bool, isLastAdmin: Bool) -> InviteDeclinePlan {
        guard requiresStepDown else { return .decline }
        guard !isLastAdmin else {
            return .blocked(L10n.string("You're this group's only admin, so you can't decline. Accept the invitation, then make another member an admin before you leave."))
        }
        return .stepDownFirst
    }
}

enum InviteDeclinePlan: Equatable {
    case decline
    case stepDownFirst
    case blocked(String)
}

/// High-frequency composer state isolated from `ConversationView` so typing,
/// voice-recorder waveform ticks, dictation updates, and attachment sheet
/// toggles only invalidate the composer chrome and never re-evaluate the
/// timeline `ForEach`.
@Observable
@MainActor
final class ConversationComposerState {
    struct EditSession {
        let id = UUID()
        let message: AppMessageRecordFfi
        let preservedDraft: String
        let preservedMediaDrafts: [MediaDraftAttachment]
        let preservedMentionState: ComposerMentionDraftState
        let preservedReplyTargetMessageIdHex: String?
    }

    struct CustomEmojiPicker: Identifiable {
        let id = UUID()
        let emoji: [CustomEmojiSendable]
    }

    var draft: String = ""
    var textOverage: Int?
    var didRestorePersistedDraft = false
    var composerChangedBeforeDraftRestore = false
    /// The saved draft couldn't be read. Writes then stop keeping files the
    /// composer never showed, so the chat can still send and clear its draft.
    var draftHydrationFailed = false
    var mediaDrafts: [MediaDraftAttachment] = []
    /// Accepted attachments still being prepared. Send waits for them so its
    /// snapshot includes every file the composer accepted.
    private(set) var preparingAttachmentCount = 0
    /// Those of them that the draft strip shows a loading tile for.
    private(set) var loadingInStripCount = 0
    var dictation = ComposerDictationController()
    var dictationPreferences = ComposerDictationPreferenceStore.shared
    /// The composer when a dictation hold began, so one changed underneath it
    /// isn't sent unseen.
    var dictationBaseline: ComposerHoldSnapshot?
    var editSession: EditSession?
    var editSaveInFlight = false
    var focusRequest = 0
    var dismissRequest = 0
    var draftSelectionUTF16: NSRange? = nil
    var caretOverride: (id: Int, location: Int)? = nil
    private var nextCaretOverrideId = 0

    func setCaretLocation(_ location: Int) {
        nextCaretOverrideId &+= 1
        caretOverride = (id: nextCaretOverrideId, location: location)
        draftSelectionUTF16 = NSRange(location: location, length: 0)
    }

    // Attachment sheet presentation state — observed only by `ConversationComposerSheetsModifier`.
    var showCameraCapture = false
    var showPhotoLibraryPicker = false
    var mediaSelection: ComposerMediaSelection?
    var showFileImporter = false
    var showLocationPicker = false
    var pollComposerSession: PollComposerSession?
    var showContactPicker = false
    var showUserPicker = false
    var showGiphySearch = false
    var showStickerPicker = false
    var customEmojiPicker: CustomEmojiPicker?
    var showDraftConflictAlert = false

    var hasPresentedSheet: Bool {
        showCameraCapture
            || showPhotoLibraryPicker
            || mediaSelection != nil
            || showFileImporter
            || showLocationPicker
            || pollComposerSession != nil
            || showContactPicker
            || showUserPicker
            || showGiphySearch
            || showStickerPicker
            || customEmojiPicker != nil
            || showDraftConflictAlert
    }

    // Imperative / non-body state: observed by `ConversationComposerInputView`
    // (for `voiceRecorder`) or read only in callbacks, never invalidating the
    // conversation timeline.
    @ObservationIgnored let voiceRecorder = VoiceMessageRecorder()
    @ObservationIgnored var voiceBaseline: ComposerHoldSnapshot?
    @ObservationIgnored var voicePreparationGeneration: UInt64 = 0
    @ObservationIgnored var voicePreparationTask: Task<Void, Never>?
    @ObservationIgnored var dictationInstallWatch: Task<Void, Never>?
    @ObservationIgnored var pasteFileTasks: [UUID: Task<Void, Never>] = [:]

    /// Counts an accepted attachment as preparing until the returned closure runs. Idempotent.
    func beginAttachmentPreparation(showsInStrip: Bool = true) -> () -> Void {
        preparingAttachmentCount += 1
        if showsInStrip { loadingInStripCount += 1 }
        var finished = false
        return { [self] in
            guard !finished else { return }
            finished = true
            preparingAttachmentCount -= 1
            if showsInStrip { loadingInStripCount -= 1 }
        }
    }

    func retireVoicePreparation() {
        voicePreparationGeneration &+= 1
        voicePreparationTask?.cancel()
        voicePreparationTask = nil
    }
    @ObservationIgnored var fileProductTicket: ProductAnalyticsRecorder.Ticket?
    @ObservationIgnored var isInputFocused = false
    @ObservationIgnored var focusSuspendedForActions = false
}

private struct ConversationComposerInputView: View {
    @Bindable var composer: ConversationComposerState
    @ObservedObject var voiceRecorder: VoiceMessageRecorder
    let viewModel: ConversationViewModel?
    let replyCloseIconSize: CGFloat
    let replyCloseHitSize: CGFloat
    let makeReplyPreview: (ConversationViewModel) -> ComposerReplyPreview?
    let makeDisabledAction: (ConversationViewModel) -> ComposerDisabledAction?
    let makeDictationBinding: () -> ComposerDictationBinding?
    let isEditSubmissionEnabled: () -> Bool
    let hasSavedDraft: () -> Bool
    let isDraftConflicted: Bool
    let onReviewDraftConflict: () -> Void
    let onCancelEdit: () -> Void
    let onCreatePoll: () -> Void
    let onCustomEmoji: () -> Void
    let onStickers: () -> Void
    let onTakePhoto: () -> Void
    let onPhotoLibrary: () -> Void
    let onAttachFile: () -> Void
    let onShareLocation: () -> Void
    let onShareContact: () -> Void
    let onShareUser: () -> Void
    let onSearchGIFs: () -> Void
    let onPasteImage: (UIImage) -> Void
    let onPasteFiles: ([ComposerPastedFileItem]) -> Void
    let onRemoveMediaDraft: (MediaDraftAttachment.ID) -> Void
    let onPreviewPreparedMedia: (MediaDraftAttachment.ID) -> Void
    let onCancelVoiceRecording: () -> Void
    let onReviewVoiceRecording: () -> Void
    let onStopVoiceRecording: () -> Void
    let onVoicePressBegan: () -> Void
    let onVoiceDragChanged: (CGSize) -> Void
    let onVoicePressEnded: () -> Void
    let onSend: () -> Void
    var agentFilesInCapability: AgentItemBody.FilesInCapability? = nil
    var topAccessory: AnyView? = nil

    var body: some View {
        VStack(spacing: 0) {
            if let viewModel, let editSession = composer.editSession {
                editBar(for: editSession, viewModel: viewModel)
            }
            let inlineAudioDraft = ComposerMediaDraftPresentation.inlineAudioDraft(in: composer.mediaDrafts)
            let mentionCandidates = inlineAudioDraft == nil ? (viewModel?.mentionCandidates(for: composer.draft) ?? []) : []
            let slashCommandSessionToken: String? = {
                guard inlineAudioDraft == nil,
                      composer.editSession == nil,
                      mentionCandidates.isEmpty,
                      let viewModel
                else { return nil }
                return viewModel.agentSlashCommandSessionToken(
                    for: composer.draft,
                    selectionUTF16: composer.draftSelectionUTF16
                )
            }()
            let slashCommandCandidates: [AgentSlashCommandCandidate] = {
                guard slashCommandSessionToken != nil, let viewModel else { return [] }
                return viewModel.agentSlashCommandCandidates(
                    for: composer.draft,
                    selectionUTF16: composer.draftSelectionUTF16
                )
            }()
            let stripAttachments = ComposerMediaDraftPresentation.stripAttachments(from: composer.mediaDrafts)
            let resolvedTopAccessory: AnyView? = topAccessory.map { accessory in
                let hasNonImageAttachment = composer.mediaDrafts.contains { draft in
                    !MediaAttachmentPolicy.canonicalMediaType(draft.mediaType).hasPrefix("image/")
                }
                let attachmentWarning = AgentActivityBarPresentation.attachmentWarning(
                    filesIn: agentFilesInCapability,
                    hasAnyAttachment: !composer.mediaDrafts.isEmpty,
                    hasNonImageAttachment: hasNonImageAttachment
                )
                return AnyView(
                    VStack(spacing: 0) {
                        if let attachmentWarning {
                            AgentAttachmentWarningBanner(message: attachmentWarning)
                        }
                        accessory
                    }
                )
            }
            if composer.editSession == nil, let message = viewModel?.customEmojiSendErrorMessage {
                CustomEmojiSendNotice(message: message) {
                    viewModel?.dismissCustomEmojiSendError()
                }
            }
            if composer.editSession == nil, isDraftConflicted, !composer.showDraftConflictAlert {
                HStack(alignment: .center, spacing: 8) {
                    Label {
                        Text("Draft changed")
                            .fixedSize(horizontal: false, vertical: true)
                    } icon: {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .foregroundStyle(.orange)
                    }
                    .font(.footnote)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .accessibilityElement(children: .combine)

                    Button("Review", action: onReviewDraftConflict)
                        .font(.footnote.weight(.semibold))
                        .frame(minHeight: 44)
                }
                .padding(.leading, 20)
                .padding(.trailing, 16)
            }
            ComposerBar(
                draft: $composer.draft,
                isSending: composer.editSaveInFlight || viewModel?.isSendingCustomEmojiMessage == true,
                hasAttachments: !composer.mediaDrafts.isEmpty,
                audioDraft: inlineAudioDraft,
                preparedAttachments: stripAttachments,
                replyPreview: composer.editSession == nil
                    ? viewModel.flatMap(makeReplyPreview)
                    : nil,
                mediaEnabled: composer.editSession == nil && (viewModel?.canAddMediaAttachments ?? false),
                disabledMessage: viewModel?.inactiveGroupMessage,
                disabledAction: viewModel.flatMap(makeDisabledAction),
                sendBlockedMessage: viewModel?.sendBlockedMessage,
                textOverage: composer.textOverage,
                voiceRecordingActive: voiceRecorder.isActive,
                voiceRecordingLocked: voiceRecorder.isLocked,
                voiceRecordingDurationSeconds: voiceRecorder.durationSeconds,
                voiceRecordingLevel: voiceRecorder.waveformSamples.last ?? 0,
                focusRequest: composer.focusRequest,
                dismissRequest: composer.dismissRequest,
                onInputFocusChange: { composer.isInputFocused = $0 },
                draftSelectionUTF16: composer.draftSelectionUTF16,
                onSelectionChange: { range in
                    if AgentSlashCommandQuery.mightContainActiveToken(in: composer.draft) {
                        if composer.draftSelectionUTF16 != range {
                            composer.draftSelectionUTF16 = range
                        }
                    } else if composer.draftSelectionUTF16 != nil {
                        composer.draftSelectionUTF16 = nil
                    }
                },
                caretOverride: composer.caretOverride,
                mentionCandidates: mentionCandidates,
                slashCommandSessionToken: slashCommandSessionToken,
                slashCommandCandidates: slashCommandCandidates,
                onSlashCommandSelect: { candidate in
                    if let nextCaret = viewModel?.applyAgentSlashCommand(
                        candidate,
                        to: &composer.draft,
                        selectionUTF16: composer.draftSelectionUTF16
                    ) {
                        composer.setCaretLocation(nextCaret)
                    }
                },
                topAccessory: resolvedTopAccessory,
                submissionEnabled: isEditSubmissionEnabled() && (composer.editSession != nil || hasSavedDraft()),
                // An edit saves without the preparing attachments, so it isn't held back by them.
                attachmentsPreparing: composer.preparingAttachmentCount > 0 && composer.editSession == nil,
                showsLoadingAttachment: composer.loadingInStripCount > 0 && composer.editSession == nil,
                submissionAccessibilityLabel: composer.editSession == nil
                    ? L10n.string("Send")
                    : L10n.string("Save edit"),
                voiceMessagesEnabled: composer.editSession == nil,
                dictation: makeDictationBinding(),
                cameraAvailable: ComposerAttachmentCapabilities.cameraAvailable,
                gifsAvailable: ComposerAttachmentCapabilities.gifsAvailable,
                pollsAvailable: composer.editSession == nil && (viewModel?.canCreatePolls ?? false),
                onCreatePoll: onCreatePoll,
                customEmojiAvailable: composer.editSession == nil && (viewModel?.canSendCustomEmoji ?? false),
                onCustomEmoji: onCustomEmoji,
                stickersAvailable: composer.editSession == nil && (viewModel?.canSendStickers ?? false),
                onStickers: onStickers,
                onTakePhoto: onTakePhoto,
                onPhotoLibrary: onPhotoLibrary,
                onAttachFile: onAttachFile,
                onShareLocation: onShareLocation,
                onShareContact: onShareContact,
                onShareUser: onShareUser,
                onSearchGIFs: onSearchGIFs,
                onPasteImage: onPasteImage,
                onPasteFiles: onPasteFiles,
                onRemoveAudioDraft: onRemoveMediaDraft,
                onRemovePreparedAttachment: onRemoveMediaDraft,
                onPreviewPreparedMedia: onPreviewPreparedMedia,
                onCancelReply: { viewModel?.restoreReplyTarget(messageIdHex: nil) },
                onCancelVoiceRecording: onCancelVoiceRecording,
                onReviewVoiceRecording: onReviewVoiceRecording,
                onStopVoiceRecording: onStopVoiceRecording,
                onVoicePressBegan: onVoicePressBegan,
                onVoiceDragChanged: onVoiceDragChanged,
                onVoicePressEnded: onVoicePressEnded,
                onMentionSelect: { candidate in
                    viewModel?.applyMentionSelection(candidate, to: &composer.draft)
                },
                onSend: onSend
            )
        }
    }

    private func editBar(for session: ConversationComposerState.EditSession, viewModel: ConversationViewModel) -> some View {
        HStack(spacing: 10) {
            Image(systemName: "pencil")
                .font(.caption.weight(.semibold))
                .foregroundStyle(Color.accentColor)
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(L10n.string("Editing message"))
                    .font(.caption.weight(.semibold))
                Text(ContentSanitizer.compactSingleLine(viewModel.displayBody(of: session.message), maxLength: 100) ?? "")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer(minLength: 8)
            Button(action: onCancelEdit) {
                Image(systemName: "xmark.circle.fill")
                    .font(.system(size: replyCloseIconSize, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(.secondary)
                    .frame(width: replyCloseHitSize, height: replyCloseHitSize)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(L10n.string("Cancel edit"))
        }
        .padding(.leading, ReplyPreviewLayout.leadingContentInset)
        .padding(.trailing, ReplyPreviewLayout.closeTrailingInset)
        .padding(.vertical, ReplyPreviewLayout.contentTopInset)
        .background(.regularMaterial, in: .rect(cornerRadius: 16))
        .overlay {
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        }
        .padding(.horizontal, ReplyPreviewLayout.outerHorizontalInset)
        .padding(.top, ReplyPreviewLayout.outerTopInset)
        .padding(.bottom, ReplyPreviewLayout.outerBottomInset)
    }
}

private struct ConversationComposerDraftObserver: View {
    let composer: ConversationComposerState
    let appState: AppState
    let draftAccountRef: String?
    let groupIdHex: String
    let isViewModelReady: Bool
    let isRuntimeReadyForDraftLoad: Bool
    let onDraftChange: (String) -> Void
    let onMediaDraftIDsChange: () -> Void
    let onFileBackedGenerationChange: () -> Void
    let onRestoreDraft: (Bool) async -> ConversationDraftLoadResult?

    var body: some View {
        Color.clear
            .accessibilityHidden(true)
            .onChange(of: composer.draft) { _, draft in
                onDraftChange(draft)
            }
            .onChange(of: composer.mediaDrafts.map(\.id)) { _, _ in
                onMediaDraftIDsChange()
            }
            .onChange(of: appState.conversationDraftStore.fileBackedGeneration) { _, _ in
                onFileBackedGenerationChange()
            }
            .task(id: ConversationDraftLoadToken(
                accountRef: draftAccountRef,
                groupIdHex: groupIdHex,
                isViewModelReady: isViewModelReady,
                runtimeGeneration: appState.runtimeGeneration,
                isRuntimeReady: isRuntimeReadyForDraftLoad,
                isEditingMessage: composer.editSession != nil
            )) {
                _ = await ConversationDraftLoadRetry.run { isFinalAttempt in
                    guard !composer.didRestorePersistedDraft, isRuntimeReadyForDraftLoad, composer.editSession == nil else { return nil }
                    return await onRestoreDraft(isFinalAttempt)
                }
            }
    }
}

private struct ConversationComposerSheetsModifier: ViewModifier {
    @Bindable var composer: ConversationComposerState
    let appState: AppState
    let viewModel: ConversationViewModel?
    let draftAccountRef: String?
    let groupIdHex: String
    let navigationInstanceId: UUID
    let remainingMediaDraftSlots: () -> Int
    let onCameraCapture: (CameraCapture) -> Void
    let onPhotoLibrarySelection: ([PhotoLibrarySelection]) -> Void
    let onApplyMediaSelection: (ComposerMediaSelection, Set<MediaDraftAttachment.ID>) -> Void
    let onAdmitSendOrWarn: () -> Bool
    let onSendSharedLocation: (Double, Double) -> Void
    let onSendSharedUser: (String?, String) -> Void
    let onAddContactCard: (CNContact) -> Void
    let onSendGiphyResult: (GiphySearchResult) -> Void
    let onRequestComposerFocus: () -> Void
    let onFileImporterResult: (Result<[URL], Error>) -> Void
    let onResolveDraftConflict: (Bool) -> Void

    private var isDraftConflicted: Bool {
        draftAccountRef.map {
            appState.conversationDraftStore.conflictedKeys.contains(
                ConversationDraftKey(accountRef: $0, groupIdHex: groupIdHex)
            )
        } ?? false
    }

    func body(content: Content) -> some View {
        content
            .alert("Draft changed", isPresented: $composer.showDraftConflictAlert) {
                Button("Keep my draft") { onResolveDraftConflict(true) }
                Button("Use saved draft", role: .destructive) { onResolveDraftConflict(false) }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("The saved draft changed while you were editing. Your text is preserved. Choose which version to keep.")
            }
            .onChange(of: isDraftConflicted, initial: true) { _, conflicted in
                composer.showDraftConflictAlert = conflicted
            }
            .onChange(of: draftAccountRef) { _, _ in
                composer.showDraftConflictAlert = isDraftConflicted
            }
            .onChange(of: groupIdHex) { _, _ in
                composer.showDraftConflictAlert = isDraftConflicted
            }
            .sheet(isPresented: $composer.showCameraCapture) {
                CameraCaptureView(
                    onCapture: { capture in
                        composer.showCameraCapture = false
                        onCameraCapture(capture)
                    },
                    onCancel: {
                        composer.showCameraCapture = false
                    }
                )
                .ignoresSafeArea()
            }
            .sheet(isPresented: $composer.showPhotoLibraryPicker) {
                PhotoLibraryPickerView(
                    selectionLimit: remainingMediaDraftSlots(),
                    budget: PhotoLibrarySelection.remainingBudget(alongside: composer.mediaDrafts),
                    onLoading: { composer.beginAttachmentPreparation() },
                    onSelection: onPhotoLibrarySelection,
                    onError: { error in
                        appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
                    },
                    onDismiss: {
                        composer.showPhotoLibraryPicker = false
                    }
                )
                .ignoresSafeArea()
            }
            .fullScreenCover(item: $composer.mediaSelection) { selection in
                ComposerMediaPreviewView(selection: selection) { includedItemIDs in
                    onApplyMediaSelection(selection, includedItemIDs)
                }
                .appAppearance()
            }
            .sheet(isPresented: $composer.showLocationPicker) {
                LocationPickerView(
                    onSend: { coordinate in
                        guard onAdmitSendOrWarn() else { return }
                        composer.showLocationPicker = false
                        onSendSharedLocation(coordinate.latitude, coordinate.longitude)
                    },
                    onCancel: { composer.showLocationPicker = false }
                )
                .appAppearance()
            }
            .sheet(isPresented: $composer.showUserPicker) {
                SharedUserPickerSheet(
                    onSelect: { name, npub in
                        guard onAdmitSendOrWarn() else { return }
                        composer.showUserPicker = false
                        onSendSharedUser(name, npub)
                    },
                    onCancel: { composer.showUserPicker = false }
                )
                .appAppearance()
            }
            .sheet(item: $composer.pollComposerSession) { session in
                PollComposerView(
                    onSend: { submission in
                        guard let viewModel,
                              session.isCurrent(
                                activeAccountRef: appState.activeAccountRef,
                                activeSessionID: composer.pollComposerSession?.id
                              )
                        else { throw PollActionError.unavailable }
                        try await viewModel.createPoll(submission)
                        if composer.pollComposerSession?.id == session.id {
                            composer.pollComposerSession = nil
                        }
                    },
                    onCancel: {
                        if composer.pollComposerSession?.id == session.id {
                            composer.pollComposerSession = nil
                        }
                    }
                )
                .appAppearance()
            }
            .sheet(isPresented: $composer.showContactPicker) {
                ContactCardPicker(
                    onPick: { contact in
                        composer.showContactPicker = false
                        onAddContactCard(contact)
                    },
                    onCancel: { composer.showContactPicker = false }
                )
            }
            .sheet(isPresented: $composer.showGiphySearch) {
                if let apiKey = GiphyBuildConfig.current().apiKey {
                    GiphySearchView(
                        client: GiphySearchClient(apiKey: apiKey),
                        onSelect: onSendGiphyResult
                    )
                    .appAppearance()
                }
            }
            .sheet(isPresented: $composer.showStickerPicker) {
                if let viewModel {
                    StickerPickerSheet(library: viewModel.stickerLibrary) { sticker in
                        guard onAdmitSendOrWarn() else { return }
                        Task { await viewModel.sendSticker(sticker) }
                    }
                    .environment(\.stickerAssets, viewModel.stickerAssets)
                    .appAppearance()
                }
            }
            .sheet(item: $composer.customEmojiPicker, onDismiss: onRequestComposerFocus) { picker in
                EmojiPickerSheet(customEmoji: picker.emoji, emojiSets: appState.emojiSetLibrary) { emoji in
                    if CustomEmojiShortcode(reactionContent: emoji) != nil {
                        composer.draft = CustomEmojiComposerText.inserting(emoji, into: composer.draft)
                    } else {
                        composer.draft += emoji
                    }
                }
                .environment(\.customEmojiStore, viewModel?.customEmojiStore)
                .appAppearance()
            }
            .fileImporter(
                isPresented: $composer.showFileImporter,
                allowedContentTypes: MediaAttachmentPolicy.fileImporterAllowedTypes,
                allowsMultipleSelection: true,
                onCompletion: onFileImporterResult
            )
            .onChange(of: composer.hasPresentedSheet, initial: true) { _, isPresented in
                if isPresented || appState.pendingChatId == nil {
                    appState.navigation.setConversationComposerSheet(
                        active: isPresented,
                        accountRef: draftAccountRef,
                        groupIdHex: groupIdHex,
                        token: navigationInstanceId
                    )
                }
            }
            .onDisappear {
                appState.navigation.setConversationComposerSheet(
                    active: false,
                    accountRef: draftAccountRef,
                    groupIdHex: groupIdHex,
                    token: navigationInstanceId
                )
            }
    }
}

struct ConversationView: View {
    @Environment(AppState.self) private var appState
    @Environment(AppAppearanceStore.self) private var appearance
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceTranscriptMotion
    @Environment(\.layoutDirection) private var layoutDirection
    @Environment(\.locale) private var locale
    @Environment(\.appDensity) private var density
    let chat: AppGroupRecordFfi
    let draftAccountRef: String?
    let initialTitle: String?
    let initialAvatarAsset: AvatarAssetFfi?
    let initialAvatarSeed: String?
    let initialOtherMember: String?
    let initialMemberCount: Int?
    let initialLeaveRequestPending: Bool
    let initialTargetMessageIdHex: String?
    let initialUnreadMessageIdHex: String?
    let forwardDestinationProvider: (() async throws -> [MessageForwardDestination])?
    let onChatListRowUpdated: ((ChatListRowFfi) -> Void)?
    let onGroupChanged: ((AppGroupRecordFfi) -> Void)?
    let onGroupLeft: ((String) -> Void)?
    let onGroupDeleted: ((String) -> Void)?
    let onDraftChanged: (() -> Void)?
    /// The reader's place (nil at the live tail), kept by the owner so a layout switch can reopen it.
    let onReaderPlaceChanged: ((String?) -> Void)?

    @Environment(\.dismiss) private var dismiss
    @Environment(\.chatDetailClose) private var chatDetailClose
    @State private var viewModel: ConversationViewModel?
    @State private var isConversationOnScreen = false
    @State private var composer = ConversationComposerState()
    @State private var showDetails = false
    @State private var openAddMembersOnDetails = false
    @Environment(ConversationSpeech.self) private var speech
    @State private var actionsTarget: ActionsTarget?
    @State private var emojiPickerTarget: ActionsTarget?
    @State private var detailsAfterEmojiPicker: ReactionDetailsTarget?
    private struct LongMessageTarget: Identifiable {
        var id: String { rowID }
        let accountRef: String?
        let runtimeGeneration: Int
        let modelID: ObjectIdentifier
        let rowID: String
        let messageID: String
    }
    @State private var longMessageTarget: LongMessageTarget?
    @State private var oversizedSearchResultID: String?
    @State private var messageInfoTarget: ActionsTarget?
    @State private var reactionDetailsTarget: ReactionDetailsTarget?
    @State private var pollVotesTarget: PollVotesTarget?
    @State private var forwardTarget: ActionsTarget?
    private struct AgentSessionControlsTarget: Identifiable {
        let agentPubkeyHex: String?
        let id = UUID()
    }
    private struct AgentSubagentThreadTarget: Identifiable {
        let taskMessageIdHex: String
        var id: String { taskMessageIdHex }
    }
    @State private var agentSessionControlsTarget: AgentSessionControlsTarget?
    @State private var agentSubagentThreadTarget: AgentSubagentThreadTarget?
    @State private var forwardSelectionTarget: ForwardSelectionTarget?
    private static let selectionIndicatorSize: CGFloat = 44
    // With the 16 pt timeline margin, received bubbles begin at 56 pt in selection.
    private static let receivedSelectionInset: CGFloat = 40
    @State private var isSelectingMessages = false
    @State private var actionsPhase: MessageActionsMenu.Phase = .source
    @State private var actionsCrossfadeExcerpt = false
    @State private var actionsReturnGeometry: (row: CGRect, body: CGSize?, documents: [String: LiftedDocumentDetails])?
    @State private var mediaOpenIntent = MediaOpenIntent()
    @State private var voicePlayback = ConversationVoicePlaybackCoordinator()
    @State private var transcriptMedia: TranscriptMediaSession?
    @State private var selectedMessageIds = Set<String>()
    @State private var showBatchDeleteConfirmation = false
    @State private var showStepDownDeclineConfirmation = false
    /// Cancelled when the invite bar goes away, so a late advisory can't wait
    /// for an answer nobody can give.
    @State private var inviteDeclineTask: Task<Void, Never>?
    @State private var batchDeleteOperationID: UUID?
    @State private var editHistoryTarget: ActionsTarget?
    @State private var reportTarget: ActionsTarget?
    @State private var blockTarget: ActionsTarget?
    @State private var pendingMessageActions = PendingMessageActionsModel<ActionsTarget>()
    @State private var deleteTarget: ActionsTarget?
    @State private var failedSendTarget: FailedSendTarget?
    @State private var senderProfileTarget: SenderProfileTarget?
    @State private var conversationViewport = ChatListViewport()
    @State private var timelineDateViewport = TimelineDateViewport()
    @State private var blockedUsers = BlockedUsersModel()
    @State private var timelineVisibility = TimelineVisibilityStore()
    @State private var measuredActionRowFrameKey: String?
    @State private var pendingActionsPresentation: PendingActionsPresentation?
    @State private var pendingActionFrameMeasurementClearTask: Task<Void, Never>?
    private let openPerformance: ConversationOpenPerformance?
    @State private var activeInPlacePerformance: ConversationOpenPerformance?
    @State private var lastMeasuredComposerOutcome: Bool??
    @State private var lastMeasuredLocalVisible = false
    @State private var popTransition = InteractivePopTransitionState()
    /// Bumped by `send()` to ask the timeline to re-pin. The composer is a
    /// sibling of the `ScrollViewReader`, so it has no `ScrollViewProxy`; this
    /// carries the request into the reader's scope.
    @State private var composerSendBottomScrollRequest = 0
    @State private var measuredTimelineTail = TimelineTailMeasurement()
    @State private var isAtTimelineBottom = true
    @State private var isUserScrollingTimeline = false
    @State private var userMovedAwayFromTimelineBottom = false
    @State private var didRequestInitialTimelinePosition = false
    @State private var isInitialTimelinePositionSettled = false
    @State private var pendingInitialPositionTarget: TimelineInitialPositionTarget?
    @State private var timelineTargetVisibility = TimelineTargetVisibilityStore()
    @State private var timelineOverscroll = TimelineOverscrollStore()
    @State private var initialPositionRequest = TimelinePositionRequest()
    @State private var appliedInitialPositionGeneration: Int?
    @State private var pendingBottomScrollRequest: TimelineBottomScrollRequest?
    @State private var pendingBottomScrollTask: Task<Void, Never>?
    @State private var lastAutomaticBottomScrollTargetID: String?
    @State private var pendingSearchMatchScrollTask: Task<Void, Never>?
    @State private var messageNavigationTarget: MessageNavigationTarget?
    @State private var pendingInPlaceJumpMessageId: String?
    @State private var pendingScrollToBottomOnWindowReady = false
    @State private var navigationInstanceId = UUID()
    @State private var visitedUnreadMentionIDs: Set<String> = []
    @State private var highlightedMentionRowID: String?
    @State private var mentionHighlightClearTask: Task<Void, Never>?
    /// The message whose quote the user tapped; the down arrow returns here first.
    @State private var replyOrigin: DownArrowStopAnchor?
    @State private var didPassFirstUnread = false
    @State private var didSeeFirstUnreadOnScreenOrAhead = false
    /// Captured while the first unread row is in the window, so it can still be
    /// placed after the bounded window drops it.
    @State private var firstUnreadOrderKey: TimelineHistoryOrderKey?
    @State private var messageNavigationTask: Task<Void, Never>?
    @State private var messageNavigationGeneration = 0
    @State private var timelineNavigations = 0
    /// A jump to a row that was not laid out, in flight until the row appears.
    @State private var timelineJumpAwaitingRow: TimelineJumpAwaitingRow?
    @State private var visibleChatRoute: VisibleChatRoute?
    @ScaledMetric(relativeTo: .caption2) private var headerTimerIconSize: CGFloat = 9
    @ScaledMetric(relativeTo: .caption)
    private var replyCloseIconSize = ReplyPreviewLayout.closeIconSize
    @ScaledMetric(relativeTo: .caption)
    private var replyCloseHitSize = ReplyPreviewLayout.closeHitSize

    private static let timelineBottomID = "conversation-timeline-bottom"
    private static let actionFrameMeasurementClearDelayNanoseconds: UInt64 = 250_000_000

    private struct ReactionEmojiCatalogTaskID: Equatable {
        let scope: CustomEmojiScope?
        let generation: Int
    }

    private struct ActionsTarget: Identifiable {
        let record: AppMessageRecordFfi
        let status: MessageStatus
        let rowId: String?
        let sourceFrame: CGRect?
        let bubbleFrame: CGRect?
        let bodySize: CGSize?
        let pressedSurface: MessageActionSurface?
        let id = UUID()

        init(
            record: AppMessageRecordFfi,
            status: MessageStatus,
            rowId: String? = nil,
            sourceFrame: CGRect? = nil,
            bubbleFrame: CGRect? = nil,
            bodySize: CGSize? = nil,
            pressedSurface: MessageActionSurface? = nil
        ) {
            self.record = record
            self.status = status
            self.rowId = rowId
            self.sourceFrame = sourceFrame
            self.bubbleFrame = bubbleFrame
            self.bodySize = bodySize
            self.pressedSurface = pressedSurface
        }
    }

    private struct PendingActionsPresentation {
        let record: AppMessageRecordFfi
        let status: MessageStatus
        let rowId: String
        let rowFrameKey: String
        let pressedSurface: MessageActionSurface?
    }

    private struct DownArrowStopAnchor: Equatable {
        let messageIdHex: String
        let orderKey: TimelineHistoryOrderKey?
    }

    /// `scrollID` can be the unread divider above the row identified by `rowID`.
    private struct MessageNavigationTarget: Equatable {
        let scrollID: String
        let rowID: String
        let anchor: UnitPoint
    }

    /// What a jump needs to be aimed again, and the navigation hold it ends.
    private struct TimelineJumpAwaitingRow {
        let itemID: String
        let rowID: String
        let anchor: UnitPoint
        let token: UUID
    }

    private struct FailedSendTarget: Identifiable {
        let rowId: String
        var id: String { rowId }
    }

    /// Extracted so the conversation body's modifier chain stays within the
    /// Swift type-checker's budget.
    private struct FailedSendDialogModifier: ViewModifier {
        @Binding var target: FailedSendTarget?
        let canRetry: (String) -> Bool
        let canDiscard: (String) -> Bool
        let onRetry: (String) -> Void
        let onDiscard: (String) -> Void

        func body(content: Content) -> some View {
            content.confirmationDialog(
                "Message not sent",
                isPresented: Binding(
                    get: { target != nil },
                    set: { if !$0 { target = nil } }
                ),
                titleVisibility: .visible,
                presenting: target
            ) { target in
                if canRetry(target.rowId) {
                    Button("Try Again") { onRetry(target.rowId) }
                }
                if canDiscard(target.rowId) {
                    Button("Delete", role: .destructive) { onDiscard(target.rowId) }
                }
                Button("Cancel", role: .cancel) {}
            }
        }
    }

    private struct ReactionDetailsTarget: Identifiable {
        let record: AppMessageRecordFfi
        let initialEmoji: String?
        var messageIdHex: String { record.messageIdHex }
        let id = UUID()
    }

    private struct PollVotesTarget: Identifiable {
        let messageIdHex: String
        /// Labels shown if the row later leaves the loaded timeline window.
        let options: [PollOptionResultFfi]
        let id = UUID()
    }

    private struct ForwardSelectionTarget: Identifiable {
        let records: [AppMessageRecordFfi]
        let id = UUID()
    }

    init(
        chat: AppGroupRecordFfi,
        accountRef: String? = nil,
        initialTitle: String? = nil,
        initialAvatarAsset: AvatarAssetFfi? = nil,
        initialAvatarSeed: String? = nil,
        initialOtherMember: String? = nil,
        initialMemberCount: Int? = nil,
        initialLeaveRequestPending: Bool = false,
        initialTargetMessageIdHex: String? = nil,
        initialUnreadMessageIdHex: String? = nil,
        initialAppState: AppState? = nil,
        openPerformance: ConversationOpenPerformance? = nil,
        forwardDestinationProvider: (() async throws -> [MessageForwardDestination])? = nil,
        onChatListRowUpdated: ((ChatListRowFfi) -> Void)? = nil,
        onGroupChanged: ((AppGroupRecordFfi) -> Void)? = nil,
        onGroupLeft: ((String) -> Void)? = nil,
        onGroupDeleted: ((String) -> Void)? = nil,
        onDraftChanged: (() -> Void)? = nil,
        onReaderPlaceChanged: ((String?) -> Void)? = nil
    ) {
        self.onReaderPlaceChanged = onReaderPlaceChanged
        self.openPerformance = openPerformance
        self.chat = chat
        self.draftAccountRef = accountRef ?? initialAppState?.activeAccountRef
        self.initialTitle = initialTitle
        self.initialAvatarAsset = initialAvatarAsset
        self.initialAvatarSeed = initialAvatarSeed
        self.initialOtherMember = initialOtherMember
        self.initialMemberCount = initialMemberCount
        self.initialLeaveRequestPending = initialLeaveRequestPending
        self.forwardDestinationProvider = forwardDestinationProvider
        self.onChatListRowUpdated = onChatListRowUpdated
        self.onGroupChanged = onGroupChanged
        self.onGroupLeft = onGroupLeft
        self.onGroupDeleted = onGroupDeleted
        self.onDraftChanged = onDraftChanged
        let targetMessageId = initialTargetMessageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialTargetMessageIdHex = targetMessageId?.isEmpty == false ? targetMessageId : nil
        let unreadMessageId = initialUnreadMessageIdHex?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.initialUnreadMessageIdHex = unreadMessageId?.isEmpty == false ? unreadMessageId : nil
        _viewModel = State(
            initialValue: initialAppState.map {
                let model = ConversationViewModel(
                    appState: $0,
                    group: chat,
                    initialTitle: initialTitle,
                    initialOtherMember: initialOtherMember,
                    initialMemberCount: initialMemberCount,
                    leaveRequestPending: initialLeaveRequestPending,
                    onChatListRowUpdated: onChatListRowUpdated
                )
                model.onReaderPlaceChanged = onReaderPlaceChanged
                return model
            }
        )
    }

    private var conversationChromeView: some View {
        ConversationTimelineContent(viewModel: viewModel, content: { timeline }, onProjectionChange: { model in
            pruneSpeech(in: model)
            reconcileVoicePlayback(in: model)
            model.search.refreshAfterTimelineChange()
        })
            .bottomInputChromeAccessory {
                // `onGeometryChange`'s transform is nonisolated and @Sendable, so
                // the observable reads happen here in `body` — which also makes
                // them tracked dependencies rather than untracked layout-time reads.
                let windowEpoch = viewModel?.windowHeader?.epoch
                let windowCanSend = viewModel?.windowHeader?.capabilities.canSend
                let peerBlocked = blockedPeerNpub != nil
                let searching = viewModel?.search.isActive == true
                let sendEnabled = viewModel?.canSendMessages == true
                composerArea
                    .frame(maxWidth: ChatSplitSelection.readableContentWidth)
                    .frame(maxWidth: .infinity)
                    // Dropped files take the same path as the file importer. Search and
                    // selection cover the composer, so they must not accept files.
                    .dropDestination(for: URL.self) { urls, _ in
                        guard !searching, !isSelectingMessages else { return false }
                        return receiveDroppedFiles(urls)
                    }
                    .onGeometryChange(for: Bool?.self) { geometry in
                        ConversationOpenPerformance.composerOutcome(
                            epoch: windowEpoch,
                            canSend: windowCanSend,
                            blocked: peerBlocked,
                            composerPresented: geometry.size.height > 0 && !isSelectingMessages
                                && !searching,
                            enabled: sendEnabled
                        )
                    } action: { value in
                        lastMeasuredComposerOutcome = value
                        currentOpenPerformance?.rendered(local: false, composer: value, recorder: appState.productAnalytics)
                    }
                    .frame(maxWidth: .infinity)
            }
            // The identity cluster is centered on the in-content header bar;
            // an inline system title would double it up.
            .productScreen(.conversation)
            .navigationTitle("")
            .navigationBarTitleDisplayMode(.inline)
            // The identity lives in an in-content header instead of a toolbar
            // item: SwiftUI paints custom toolbar content only after the push
            // settles, which blanked the header for ~1s on every entry. In
            // content it is present from the first frame, and the custom back
            // button can resign the keyboard before popping so it no longer
            // flashes mid-screen during the transition.
            .toolbar(.hidden, for: .navigationBar)
            // Hiding the bar also takes the back button's screen-edge pop
            // gesture with it; this puts the swipe-back to Chats back.
            .background {
                ConversationNavigationBarVisibility()
                    .accessibilityHidden(true)
                // Only pushed conversations (compact stack) need the custom back-swipe
                // enabler; in regular-width split view the conversation is the detail
                // stack root and UIKit handles edge-swiping pushed Chat Info/Profile views.
                if chatDetailClose == nil {
                    InteractivePopGestureEnabler(
                        onBegin: beginPopTransition,
                        onFinish: finishPopTransition
                    )
                        .accessibilityHidden(true)
                }
                // Command-W closes the chat through the same path as the back control.
                Button("Close Chat") { navigateBack() }
                    .keyboardShortcut("w", modifiers: .command)
                    .frame(width: 0, height: 0)
                    .opacity(0)
                    .accessibilityHidden(true)
            }
            .compatibleTopSafeAreaBar {
                VStack(spacing: 0) {
                    if viewModel?.search.isActive != true {
                        conversationHeaderBar
                    }
                    searchBarInset
                    if let viewModel {
                        GroupRecoveryView(
                            model: viewModel.recovery,
                            groupID: viewModel.group.groupIdHex,
                            memberAccountIds: Set(viewModel.members.map(\.memberIdHex))
                        ) {
                            _ = await viewModel.refreshGroupManagement()
                            await viewModel.refreshTimelineWindowAfterLocalPrune()
                        }
                    }
                }
            }
            .overlay { messageActionsOverlay }
            .onChange(of: actionTargetUnavailable) { _, unavailable in
                if unavailable { dismissActions(resumingComposerFocus: true) }
            }
            // An isPresented push fights navigation-path swaps: unwind it
            // before the pending chat replaces the stack, or the details page
            // re-asserts itself over the new conversation.
            .onChange(of: appState.pendingChatId) { _, pending in
                if pending != nil {
                    showDetails = false
                    senderProfileTarget = nil
                    longMessageTarget = nil
                } else {
                    appState.navigation.setConversationOverlay(
                        active: hasPresentedNavigationOrSheet,
                        accountRef: draftAccountRef,
                        groupIdHex: chat.groupIdHex,
                        token: navigationInstanceId
                    )
                }
            }
            .onChange(of: hasPresentedNavigationOrSheet, initial: true) { _, isPresented in
                if isPresented || appState.pendingChatId == nil {
                    appState.navigation.setConversationOverlay(
                        active: isPresented,
                        accountRef: draftAccountRef,
                        groupIdHex: chat.groupIdHex,
                        token: navigationInstanceId
                    )
                }
            }
            .onChange(of: appState.navigation.pendingInPlaceJump) { _, jump in
                guard let jump,
                      jump.groupIdHex == chat.groupIdHex,
                      jump.accountRef == draftAccountRef
                else { return }
                handleInPlaceJump(jump)
            }
            .onChange(of: viewModel?.hasActiveWindowSubscription) { _, isActive in
                if isActive == true {
                    handleWindowSubscriptionReady()
                }
            }
            .onChange(of: viewModel?.conversationWindow?.revision) { _, _ in
                handleWindowSubscriptionReady()
            }
            .navigationDestination(item: $senderProfileTarget) { target in
                ProfileContentView(npub: target.npub, allowsRemoteAvatars: viewModel?.showsAvatars ?? false)
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbarRole(.editor)
            }
            .navigationDestination(isPresented: $showDetails) {
                if let viewModel {
                    GroupDetailsView(
                        viewModel: viewModel,
                        openAddMembersOnAppear: openAddMembersOnDetails,
                        onGroupChanged: { group in
                            onGroupChanged?(group)
                        },
                        onGroupLeft: { groupIdHex in
                            showDetails = false
                            onGroupLeft?(groupIdHex)
                        },
                        onGroupDeleted: { groupIdHex in
                            showDetails = false
                            onGroupDeleted?(groupIdHex)
                        }
                    )
                    .onDisappear { openAddMembersOnDetails = false }
                }
            }
    }

    private var conversationMessageSheets: some View {
        conversationChromeView
            .onChange(of: viewModel?.searchRowContext) { _, _ in
                viewModel?.search.refreshAfterTimelineChange()
            }
            .onChange(of: AttachmentPresentationState.shared.revision) { _, _ in
                viewModel?.search.refreshAfterTimelineChange()
                Task { await revalidateActiveVoiceAttachment() }
            }
            .onChange(of: speechScope.route) {
                longMessageTarget = nil
                speech.reset()
                configureVoicePlayback()
            }
            .onChange(of: currentVoicePlaybackScope, initial: true) { _, _ in
                configureVoicePlayback()
            }
            .task(id: speech.retentionCheck(in: speechScope)) { await revalidateSpeech(in: speechScope) }
            .sheet(item: $longMessageTarget) { target in
                NavigationStack {
                    longMessageReader(target)
                        .environment(\.copyMessageLink, MessageLinkCopyAction(presenting: appState))
                        .toolbar {
                            ToolbarItem(placement: .confirmationAction) {
                                Button("Done") { longMessageTarget = nil }
                            }
                        }
                }
                .appAppearance()
            }
            .environment(\.mediaOpenIntent, mediaOpenIntent)
            .environment(\.voicePlaybackCoordinator, voicePlayback)
            .onAppear {
                configureVoicePlayback()
            }
            .onDisappear {
                mediaOpenIntent.invalidate()
                voicePlayback.teardown()
            }
            .sheet(item: $transcriptMedia, onDismiss: { mediaOpenIntent.invalidate() }) { session in
                if let viewModel {
                    TranscriptMediaSessionView(session: session, conversation: viewModel,
                        onDismiss: { transcriptMedia = nil }) { target in
                        TranscriptHistoryGalleryView(openingItem: target.item, initialData: target.initialData, conversation: viewModel,
                            openingSelection: target.pending, gifRowID: target.gifRowID, restored: target.restored,
                            didDisplay: session.didDisplay, onLoadMedia: mediaLoader(for: viewModel),
                            forwardingContext: forwardingContext(for: viewModel),
                            onGoToMessage: { navigateToTimelineMessage($0, viewModel: viewModel) },
                            onDismiss: { transcriptMedia = nil })
                    }
                    .appAppearance()
                } else {
                    Color.clear.onAppear { transcriptMedia = nil }
                }
            }
            .sheet(item: $emojiPickerTarget, onDismiss: {
                if let details = detailsAfterEmojiPicker {
                    detailsAfterEmojiPicker = nil
                    reactionDetailsTarget = details
                }
            }) { target in
                if let viewModel {
                    EmojiPickerSheet(
                        quickReactions: appState.quickReactions,
                        onQuickReactionsSave: appState.setQuickReactions,
                        customEmoji: viewModel.canSendMediaAttachments ? viewModel.customEmojiSendables : [],
                        emojiSets: viewModel.canSendMediaAttachments ? appState.emojiSetLibrary : nil,
                        onPick: { emoji in
                            if queueReactionIfNotReady(emoji, on: target.record, status: target.status, viewModel: viewModel) { return }
                            Task { @MainActor in
                                await handlePickedReaction(emoji, on: target.record, viewModel: viewModel) { details in
                                    detailsAfterEmojiPicker = details
                                }
                            }
                        }
                    )
                    .environment(\.customEmojiStore, viewModel.customEmojiStore)
                    .appAppearance()
                }
            }
            .sheet(item: $messageInfoTarget) { target in
                MessageInfoSheet(record: target.record, status: target.status, conversation: viewModel)
                    .appAppearance()
            }
            .sheet(item: $reactionDetailsTarget) { target in
                if let viewModel {
                    ReactionDetailsSheet(
                        messageIdHex: target.messageIdHex,
                        viewModel: viewModel,
                        initialEmoji: target.initialEmoji,
                        onRemoveOwnReactions: {
                            pendingMessageActions.supersedeReactions(messageIdHex: target.messageIdHex)
                            Task {
                                await viewModel.removeOwnReactions(from: target.record)
                                if reactionDetailsTarget?.id == target.id, viewModel.reactions(for: target.messageIdHex).isEmpty {
                                    reactionDetailsTarget = nil
                                }
                            }
                        }
                    )
                    .environment(\.customEmojiStore, viewModel.customEmojiStore)
                    .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
                    .environment(\.requestsAvatars, !viewModel.avatarsHeld)
                    .appAppearance()
                }
            }
            .sheet(item: $pollVotesTarget) { target in
                if let viewModel {
                    PollVotesSheet(
                        messageIdHex: target.messageIdHex,
                        initialOptions: target.options,
                        viewModel: viewModel,
                        blockedAccountIds: blockedUsers.blockedAccountIds
                    )
                    .environment(\.requestsAvatars, !viewModel.avatarsHeld)
                    .appAppearance()
                }
            }
            .sheet(item: $agentSessionControlsTarget) { target in
                if let viewModel {
                    AgentSessionControlsSheet(
                        viewModel: viewModel,
                        initialAgentPubkeyHex: target.agentPubkeyHex
                    ) { text in
                        insertAgentDraftText(text)
                    }
                    .appAppearance()
                }
            }
            .sheet(item: $agentSubagentThreadTarget) { target in
                if let viewModel {
                    AgentSubagentThreadView(
                        viewModel: viewModel,
                        rootTaskMessageIdHex: target.taskMessageIdHex,
                        onOpenSessionControls: { session in
                            agentSubagentThreadTarget = nil
                            agentSessionControlsTarget = AgentSessionControlsTarget(agentPubkeyHex: session.sender)
                        },
                        onInsertDraftText: { text in
                            agentSubagentThreadTarget = nil
                            insertAgentDraftText(text)
                        }
                    )
                    .appAppearance()
                }
            }
            .sheet(item: $forwardTarget) { target in
                if let viewModel {
                    ForwardMessageSheet(
                        message: target.record,
                        viewModel: viewModel,
                        destinationProvider: {
                            if let forwardDestinationProvider {
                                return try await forwardDestinationProvider()
                            }
                            return try await viewModel.forwardDestinations()
                        }
                    )
                        .appAppearance()
                }
            }
            .sheet(item: $forwardSelectionTarget) { target in
                if let viewModel {
                    ForwardMessageSheet(
                        messages: target.records,
                        viewModel: viewModel,
                        destinationProvider: {
                            if let forwardDestinationProvider {
                                return try await forwardDestinationProvider()
                            }
                            return try await viewModel.forwardDestinations()
                        }
                    )
                    .appAppearance()
                }
            }
            .confirmationDialog(
                L10n.plural("Delete %lld selected messages?", Int64(selectedMessageIds.count)),
                isPresented: $showBatchDeleteConfirmation,
                titleVisibility: .visible
            ) {
                Button(L10n.string("Delete"), role: .destructive) {
                    deleteSelectedMessages()
                }
                Button(L10n.string("Cancel"), role: .cancel) {}
            }
            .sheet(item: $reportTarget) { target in
                if let viewModel {
                    ReportMessageSheet(conversation: viewModel, message: target.record).appAppearance()
                }
            }
            .confirmationDialog(
                L10n.string("Block this user?"),
                isPresented: Binding(
                    get: { blockTarget != nil },
                    set: { if !$0 { blockTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: blockTarget
            ) { target in
                if ModerationReportSender.isAvailable(appState) {
                    Button(L10n.string("Block and Report"), role: .destructive) {
                        blockAuthor(of: target.record, reporting: true)
                    }
                }
                Button(L10n.string("Block User"), role: .destructive) {
                    blockAuthor(of: target.record, reporting: false)
                }
                Button(L10n.string("Cancel"), role: .cancel) {}
            } message: { _ in
                if ModerationReportSender.isAvailable(appState) {
                    Text("You won't see their messages. Block and Report also notifies the White Noise team.")
                } else {
                    Text("You won't see their messages.")
                }
            }
            .sheet(item: $editHistoryTarget) { target in
                if let viewModel {
                    EditHistorySheet(rows: [], editCount: viewModel.editCount(for: target.record.messageIdHex)) { before in
                        try await viewModel.loadEditHistory(messageID: target.record.messageIdHex, before: before)
                    }
                        .appAppearance()
                }
            }
            .confirmationDialog(
                L10n.string("Delete message?"),
                isPresented: Binding(
                    get: { deleteTarget != nil },
                    set: { if !$0 { deleteTarget = nil } }
                ),
                titleVisibility: .visible,
                presenting: deleteTarget
            ) { target in
                if let viewModel {
                    let capability = viewModel.deleteCapability(for: target.record)
                    if capability.canDeleteForMe {
                        Button(L10n.string("Delete for me"), role: .destructive) {
                            Task { _ = await viewModel.deleteMessageForMe(target.record) }
                        }
                    }
                    if capability.canDeleteForEveryone {
                        Button(L10n.string("Delete for everyone"), role: .destructive) {
                            Task { await viewModel.deleteMessageForEveryone(target.record) }
                        }
                    }
                }
                Button(L10n.string("Cancel"), role: .cancel) {}
            } message: { target in
                if let viewModel {
                    messageDeleteSupportingText(for: target.record, viewModel: viewModel)
                }
            }
            .modifier(FailedSendDialogModifier(
                target: $failedSendTarget,
                canRetry: { viewModel?.canRetryFailedSend(rowId: $0) ?? false },
                canDiscard: { viewModel?.canDiscardFailedSend(rowId: $0) ?? false },
                onRetry: { rowId in Task { await viewModel?.retryFailedSend(rowId: rowId) } },
                onDiscard: { viewModel?.discardFailedSend(rowId: $0) }
            ))
    }

    private var conversationAttachmentSheets: some View {
        conversationMessageSheets
            .modifier(ConversationComposerSheetsModifier(
                composer: composer,
                appState: appState,
                viewModel: viewModel,
                draftAccountRef: draftAccountRef,
                groupIdHex: chat.groupIdHex,
                navigationInstanceId: navigationInstanceId,
                remainingMediaDraftSlots: { remainingMediaDraftSlots },
                onCameraCapture: addCameraCapture,
                onPhotoLibrarySelection: addPhotoLibrarySelections,
                onApplyMediaSelection: applyComposerMediaSelection,
                onAdmitSendOrWarn: admitSendOrWarn,
                onSendSharedLocation: sendSharedLocation,
                onSendSharedUser: sendSharedUser,
                onAddContactCard: addContactCard,
                onSendGiphyResult: sendGiphyResult,
                onRequestComposerFocus: requestComposerFocus,
                onFileImporterResult: addFileImporterResult,
                onResolveDraftConflict: resolveDraftConflict
            ))
    }

    private var conversationRuntimeTasks: some View {
        conversationAttachmentSheets
            .background {
                ConversationComposerDraftObserver(
                    composer: composer,
                    appState: appState,
                    draftAccountRef: draftAccountRef,
                    groupIdHex: chat.groupIdHex,
                    isViewModelReady: viewModel != nil,
                    isRuntimeReadyForDraftLoad: isRuntimeReadyForDraftLoad,
                    onDraftChange: { draft in
                        if composer.editSession == nil {
                            persistComposerChange(text: draft)
                        }
                        refreshComposerTextOverage()
                        if draft.isEmpty {
                            viewModel?.dismissCustomEmojiSendError()
                        }
                    },
                    onMediaDraftIDsChange: {
                        reconcileDraftMediaUploads()
                        if composer.editSession == nil {
                            persistComposerChange()
                        }
                    },
                    onFileBackedGenerationChange: {
                        // A large attachment MDK now holds can pre-upload.
                        reconcileDraftMediaUploads()
                    },
                    onRestoreDraft: { isFinalAttempt in
                        await restorePersistedDraft(surfacesTransientFailures: isFinalAttempt)
                    }
                )
            }
            .task(id: viewModel?.composerLoadingTaskID) {
                await viewModel?.waitForComposerLoadingGracePeriod()
            }
            .task(id: ConversationRuntimeStartToken(
                accountRef: appState.activeAccountRef,
                runtimeGeneration: appState.runtimeGeneration,
                isRuntimeWarmingUp: appState.isRuntimeWarmingUp
            )) {
                if viewModel == nil {
                    viewModel = ConversationViewModel(
                        appState: appState,
                        group: chat,
                        initialTitle: initialTitle,
                        initialOtherMember: initialOtherMember,
                        initialMemberCount: initialMemberCount,
                        leaveRequestPending: initialLeaveRequestPending,
                        onChatListRowUpdated: onChatListRowUpdated
                    )
                    viewModel?.onReaderPlaceChanged = onReaderPlaceChanged
                }
                viewModel?.openingMessageId = pendingInPlaceJumpMessageId
                    ?? (initialTargetMessageIdHex == initialUnreadMessageIdHex ? nil : initialTargetMessageIdHex)
                let viewport = conversationViewport
                viewModel?.windowWillChange = { [weak model = viewModel] snapshot in
                    guard let model, TimelineInitialTargetScrollPolicy.restoresPlaceAcrossWindowReplacement(
                        isFollowingLatest: model.viewportIntent == .followingLatest,
                        didFinishPositioning: isInitialTimelinePositionSettled
                    ) else {
                        viewport.cancelRestoration()
                        return
                    }
                    // A page replacement must not inherit the previous page's bottom.
                    isAtTimelineBottom = false
                    userMovedAwayFromTimelineBottom = true
                    cancelPendingBottomScroll()
                    viewport.prepare(for: snapshot, displayID: { model.displayID(for: $0) },
                                     lazyRowIDs: model.conversationWindow?.messages.map {
                                         model.displayID(for: $0.timeline.messageIdHex)
                                     } ?? [])
                }
                viewModel?.windowDidChange = { viewport.followPendingRow() }
                reconcileDraftMediaUploads()
                await viewModel?.start()
            }
            .task(id: ConversationRuntimeStartToken(
                accountRef: appState.activeAccountRef,
                runtimeGeneration: appState.runtimeGeneration,
                isRuntimeWarmingUp: appState.isRuntimeWarmingUp
            )) {
                // Local read, so typed `:shortcode:` from installed sets sends.
                guard !appState.isRuntimeWarmingUp else { return }
                await appState.emojiSetLibrary.loadInstalledIfNeeded()
            }
            .task(id: blockedPeerSubscriptionKey) {
                // Groups subscribe too: a blocked member's messages are
                // withheld from every conversation, not just a direct chat.
                await blockedUsers.run(using: appState, target: blockedPeerTarget)
            }
            .task(id: BlockedAuthorsToken(
                account: appState.activeAccountRef,
                accountIdHexes: blockedUsers.blockedAccountIds(for: appState.activeAccountRef),
                isViewModelReady: viewModel != nil
            )) {
                viewModel?.applyBlockedAuthors(blockedUsers.blockedAccountIds(for: appState.activeAccountRef))
            }
            .task(id: appState.groupRecoveryUpdate) {
                guard let update = appState.groupRecoveryUpdate, update.groupID == chat.groupIdHex,
                      update.accountID == appState.activeAccount?.accountIdHex else { return }
                await viewModel?.handleGroupStateUpdated(using: appState)
            }
            .task(id: appState.groupMembershipUpdate) {
                guard let update = appState.groupMembershipUpdate, update.groupID == chat.groupIdHex,
                      update.accountID == appState.activeAccount?.accountIdHex else { return }
                _ = await viewModel?.refreshGroupManagement()
                await viewModel?.handleGroupStateUpdated(using: appState)
            }
    }

    private var conversationStateObservers: some View {
        conversationRuntimeTasks
            .onChange(of: appState.canUseRuntimeForForegroundWork) { _, canUse in
                if canUse {
                    viewModel?.flushPendingReadMarksIfNeeded()
                }
            }
            .onChange(of: appState.streamingDebugEnabled) { _, _ in
                viewModel?.refreshStreamingDebugPresentation()
            }
            .onChange(of: appState.profileRefreshGeneration) { _, _ in
                viewModel?.refreshProfileDependentTimelineProjections()
                refreshComposerTextOverage()
            }
            .onChange(of: viewModel?.groupMlsRefreshGeneration) { _, _ in
                refreshComposerTextOverage()
            }
            .onChange(of: viewModel?.mentionRosterResolution) { _, _ in
                refreshComposerTextOverage()
            }
            .onChange(of: timestampRenderKey, initial: true) { _, key in
                viewModel?.applyTimestampRenderGeneration(key.generation, formatGeneration: key.formatGeneration)
            }
            .onChange(of: relativeTimestampRefreshActive, initial: true) { _, active in
                viewModel?.setRelativeTimestampRefreshActive(active)
            }
            .onChange(of: appState.retentionSweepGeneration) { _, _ in
                guard appState.retentionSweepPrunedGroupIds.contains(chat.groupIdHex) else { return }
                Task { await viewModel?.refreshTimelineWindowAfterLocalPrune() }
            }
            .onReceive(NotificationCenter.default.publisher(for: AppLanguage.didChangeNotification)) { _ in
                viewModel?.refreshProfileDependentTimelineProjections()
            }
            .onChange(of: viewModel?.inactiveGroupMessage != nil) { _, composerHidden in
                handleComposerAvailabilityChange(composerHidden: composerHidden)
            }
            .modifier(PendingMessageActionResumer(
                canSend: viewModel?.canSendMessages,
                canMutate: blockedUsers.canMutate,
                accountRef: appState.activeAccountRef,
                overlayOpen: actionsTarget != nil || emojiPickerTarget != nil || reactionDetailsTarget != nil
                    || blockTarget != nil,
                nextDeadline: pendingMessageActions.nextDeadline,
                onChange: resumePendingMessageActions,
                onDeadline: {
                    guard let deadline = pendingMessageActions.nextDeadline else { return }
                    try? await Task.sleep(for: .seconds(max(0, deadline.timeIntervalSinceNow)))
                    guard !Task.isCancelled else { return }
                    resumePendingMessageActions()
                }
            ))
            .onReceive(NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)) { _ in
                composer.dictation.cancel()
            }
            .onReceive(NotificationCenter.default.publisher(for: AVAudioSession.interruptionNotification)) { notification in
                // A call or another app took the microphone.
                if DictationInterruptionPolicy.cancelsDictation(notification.userInfo) {
                    composer.dictation.cancel()
                }
            }
    }

    var body: some View {
        conversationStateObservers
            .onChange(of: viewModel?.acceptedCustomEmojiSend?.id) { _, id in
                if id != nil { reconcileAcceptedCustomEmojiSend() }
            }
            .onChange(of: viewModel?.replyTargetMessageIdHex) { _, _ in
                if composer.editSession == nil {
                    persistComposerChange()
                }
            }
            .onAppear {
                visibleChatRoute = appState.beginViewingChat(groupIdHex: chat.groupIdHex)
                isConversationOnScreen = true
                appState.navigation.setMountedConversation(
                    active: true,
                    accountRef: draftAccountRef,
                    groupIdHex: chat.groupIdHex,
                    token: navigationInstanceId
                )
            }
            .onChange(of: acceptsIncomingFiles, initial: true) { _, accepts in
                if accepts { attachIncomingFiles() }
            }
            .onDisappear {
                isConversationOnScreen = false
                appState.navigation.setMountedConversation(
                    active: false,
                    accountRef: draftAccountRef,
                    groupIdHex: chat.groupIdHex,
                    token: navigationInstanceId
                )
                if !showDetails && senderProfileTarget == nil {
                    appState.navigation.setConversationOverlay(
                        active: false,
                        accountRef: draftAccountRef,
                        groupIdHex: chat.groupIdHex,
                        token: navigationInstanceId
                    )
                }
                if appState.navigation.pendingChatPerformance !== activeInPlacePerformance {
                    activeInPlacePerformance?.finish(.cancelled, recorder: appState.productAnalytics)
                }
                activeInPlacePerformance = nil
                if let visibleChatRoute {
                    appState.endViewingChat(visibleChatRoute)
                }
                composer.voiceRecorder.cancelIfActive()
                composer.retireVoicePreparation()
                composer.dictation.cancel()
                composer.dictationInstallWatch?.cancel()
                composer.dictationInstallWatch = nil
                for task in composer.pasteFileTasks.values {
                    task.cancel()
                }
                composer.pasteFileTasks.removeAll()
                viewModel?.search.end()
                cancelPendingTimelineFollowUpWork()
                actionsTarget = nil
                actionsReturnGeometry = nil
                composer.focusSuspendedForActions = false
                dismissKeyboard()
                if let editSession = composer.editSession {
                    persistDraft(
                        editSession.preservedMentionState,
                        mediaAttachments: editSession.preservedMediaDrafts,
                        replyToMessageIdHex: editSession.preservedReplyTargetMessageIdHex
                    )
                } else {
                    persistCurrentDraft()
                }
                onDraftChanged?()
                exitMessageSelection()
                Task { await appState.conversationDraftStore.flush() }
            }
    }

    private struct TimestampRenderKey: Equatable {
        let generation: Int
        let formatGeneration: Int
        let hasViewModel: Bool
    }

    /// Includes view-model readiness so a generation that changed before the
    /// view model existed is still applied once it does.
    private var timestampRenderKey: TimestampRenderKey {
        TimestampRenderKey(
            generation: appState.markdownTimestampClock.generation,
            formatGeneration: appState.markdownTimestampClock.formatGeneration,
            hasViewModel: viewModel != nil
        )
    }

    private var relativeTimestampRefreshActive: Bool {
        viewModel != nil && isConversationOnScreen && appState.isAppSceneActive
    }

    private var blockedPeerSubscriptionKey: String {
        "\(appState.activeAccountRef ?? "")/\(appState.runtimeGeneration)/\(appState.canUseLiveRuntimeWork)/\(blockedPeerTarget ?? "")/\(viewModel != nil)"
    }

    /// Only a direct chat has a peer whose block state gates the composer; a
    /// group still needs the list, so it subscribes with no resolved target.
    private var blockedPeerTarget: String? {
        guard viewModel?.groupDisplay.isDirectMessage == true else { return nil }
        return viewModel?.otherMember
    }

    /// The blocked peer is the conversation's own DM partner, so the undo runs
    /// against the live subscription this screen already owns rather than
    /// resolving the reference again.
    private func unblockConversationPeer() {
        guard let peer = viewModel?.otherMember else { return }
        Task { await blockedUsers.setBlocked(false, userId: peer, using: appState) }
    }

    private var blockedPeerNpub: String? {
        guard viewModel?.groupDisplay.isDirectMessage == true,
              let peer = viewModel?.otherMember,
              blockedUsers.isConfirmedBlocked(peer, accountRef: appState.activeAccountRef) else { return nil }
        return IdentityPresentation.canonicalNpub(accountIdHex: peer)
    }

    // MARK: - Composer + reply

    @ViewBuilder
    private var composerArea: some View {
        if let viewModel, viewModel.search.isActive {
            ConversationSearchControls(search: viewModel.search, oversizedResultID: oversizedSearchResultID)
        } else if isSelectingMessages, let viewModel {
            messageSelectionBar(viewModel: viewModel)
        } else if let viewModel, viewModel.hasPendingInvite {
            inviteResponseArea(viewModel: viewModel)
        } else if let blockedPeerNpub {
            BlockedConversationNotice(
                npub: blockedPeerNpub,
                canUnblock: blockedUsers.canMutate,
                isUnblocking: blockedUsers.isSaving,
                onUnblock: unblockConversationPeer
            )
        } else {
            let primaryAgentParticipant = viewModel?.primaryAgentParticipant
            let agentAccessory: AnyView? = {
                guard let viewModel, let participant = primaryAgentParticipant else { return nil }
                return AnyView(
                    AgentBottomActivityBar(
                        participant: participant,
                        activeSubagents: viewModel.activeRunningAgentSubagents,
                        waitingInteractions: viewModel.allWaitingAgentInteractions,
                        canSendMessages: viewModel.canSendMessages,
                        showsAgentName: !viewModel.groupDisplay.isDirectMessage,
                        agentDisplayName: { viewModel.windowDisplayName(for: $0) },
                        onStopRunningTurn: { turn in
                            Task {
                                await viewModel.sendAgentInterrupt(
                                    agentPubkeyHex: turn.sender,
                                    targetEventIdHex: turn.messageIdHex
                                )
                            }
                        },
                        onTapWaiting: { waiting in
                            if let task = waiting.parentSubagentTask {
                                dismissKeyboard()
                                agentSubagentThreadTarget = AgentSubagentThreadTarget(taskMessageIdHex: task.messageIdHex)
                            } else {
                                navigateToTimelineMessage(waiting.item.messageIdHex, viewModel: viewModel)
                            }
                        },
                        onOpenSubagentThread: { task in
                            dismissKeyboard()
                            agentSubagentThreadTarget = AgentSubagentThreadTarget(taskMessageIdHex: task.messageIdHex)
                        },
                        onOpenSessionControls: { agentHex in
                            dismissKeyboard()
                            agentSessionControlsTarget = AgentSessionControlsTarget(agentPubkeyHex: agentHex)
                        }
                    )
                )
            }()
            ConversationComposerInputView(
                composer: composer,
                voiceRecorder: composer.voiceRecorder,
                viewModel: viewModel,
                replyCloseIconSize: replyCloseIconSize,
                replyCloseHitSize: replyCloseHitSize,
                makeReplyPreview: composerReplyPreview(viewModel:),
                makeDisabledAction: blockedLeaveComposerAction(viewModel:),
                makeDictationBinding: { composerDictationBinding },
                isEditSubmissionEnabled: { editSubmissionEnabled },
                hasSavedDraft: { composerHasSavedDraft },
                isDraftConflicted: draftAccountRef.map {
                    appState.conversationDraftStore.conflictedKeys.contains(
                        ConversationDraftKey(accountRef: $0, groupIdHex: chat.groupIdHex)
                    )
                } ?? false,
                onReviewDraftConflict: { composer.showDraftConflictAlert = true },
                onCancelEdit: cancelEdit,
                onCreatePoll: openPollComposer,
                onCustomEmoji: openComposerCustomEmojiPicker,
                onStickers: { composer.showStickerPicker = true },
                onTakePhoto: takePhoto,
                onPhotoLibrary: openPhotoLibrary,
                onAttachFile: openFileImporter,
                onShareLocation: openLocationPicker,
                onShareContact: openContactPicker,
                onShareUser: openUserPicker,
                onSearchGIFs: openGiphySearch,
                onPasteImage: pasteImage,
                onPasteFiles: pasteFiles,
                onRemoveMediaDraft: removeMediaDraft,
                onPreviewPreparedMedia: previewPreparedMedia,
                onCancelVoiceRecording: cancelVoiceRecording,
                onReviewVoiceRecording: reviewLockedVoiceRecording,
                onStopVoiceRecording: stopLockedVoiceRecording,
                onVoicePressBegan: beginVoicePress,
                onVoiceDragChanged: updateVoiceDrag,
                onVoicePressEnded: endVoicePress,
                onSend: send,
                agentFilesInCapability: primaryAgentParticipant?.filesInCapability,
                topAccessory: agentAccessory
            )
        }
    }

    private func messageSelectionBar(viewModel: ConversationViewModel) -> some View {
        let records = selectedMessageRecords(viewModel: viewModel)
        let canForward = MessageSelectionPolicy.canForward(
            selectedCount: records.count,
            anyForwardable: records.contains { MessageForwardingPolicy.forwardableText(for: $0) != nil }
        )
        let canDelete = MessageSelectionPolicy.canDelete(
            selectedCount: records.count,
            allDeletable: records.allSatisfy {
                // Same per-message rules as the single-message menu: admins
                // can delete others' messages, members only their own.
                viewModel.deleteCapability(for: $0).canDeleteForEveryone
                    && !viewModel.isDeleted($0.messageIdHex)
            }
        )

        let bodies = records.map { viewModel.copyBody(of: $0) }
        let canCopy = MessageSelectionPolicy.canCopy(
            selectedCount: records.count,
            anyHasText: bodies.contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
        )

        return HStack(spacing: 10) {
            if batchDeleteInFlight {
                ProgressView()
                    .frame(width: WNSecondaryButtonStyle.Metrics.circleDiameter,
                           height: WNSecondaryButtonStyle.Metrics.circleDiameter)
                    .wnLiftedChrome(in: .circle)
            } else {
                WNIconButton(title: "Delete selected messages", systemImage: "trash") {
                    showBatchDeleteConfirmation = true
                }
                .disabled(!canDelete)
            }

            Spacer(minLength: 0)

            Text(L10n.plural("%lld selected", Int64(records.count)))
                .font(.body.weight(.medium))
                .contentTransition(.numericText())
                .padding(.horizontal, 18)
                .frame(minHeight: WNSecondaryButtonStyle.Metrics.circleDiameter)
                .wnLiftedChrome(in: .capsule)

            Spacer(minLength: 0)

            WNIconButton(title: "Copy selected messages", systemImage: "doc.on.doc") {
                SensitiveClipboard.copyLocalOnly(MessageSelectionPolicy.combinedCopyText(bodies))
                Haptics.tap()
                exitMessageSelection()
            }
            .disabled(!canCopy)

            WNIconButton(title: "Forward selected messages", systemImage: "arrowshape.turn.up.right") {
                forwardSelectionTarget = ForwardSelectionTarget(records: records)
                exitMessageSelection()
            }
            .disabled(!canForward)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func inviteResponseArea(viewModel: ConversationViewModel) -> some View {
        VStack(spacing: 12) {
            Label {
                Text(invitationText(viewModel: viewModel))
            } icon: {
                Image(systemName: "envelope.badge")
            }
            .font(.footnote)
            .foregroundStyle(.secondary)
            .multilineTextAlignment(.center)
            .fixedSize(horizontal: false, vertical: true)
            .accessibilityElement(children: .combine)

            HStack(spacing: 12) {
                WNButton(
                    title: "Decline",
                    emphasis: .secondary,
                    isLoading: viewModel.inviteActionInFlight == .declining
                ) {
                    prepareInviteDecline(viewModel: viewModel)
                }
                .disabled(viewModel.inviteActionInFlight == .accepting)

                WNButton(
                    title: "Accept",
                    isLoading: viewModel.inviteActionInFlight == .accepting
                ) {
                    acceptInvite(viewModel: viewModel)
                }
                .disabled(viewModel.inviteActionInFlight == .declining)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 10)
        .padding(.bottom, 12)
        .confirmationDialog(
            L10n.string("Decline invitation?"),
            isPresented: $showStepDownDeclineConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.string("Step Down and Decline"), role: .destructive) {
                inviteDeclineTask = Task { await finishInviteDecline(viewModel: viewModel, steppingDown: true) }
            }
            Button(L10n.string("Cancel"), role: .cancel) {}
        } message: {
            Text("You were added as an admin. You'll step down as admin first, then decline. Group members will see that you stepped down.")
        }
        .groupChangeAdvisoryAlert(viewModel.advisoryPrompter)
        .onDisappear {
            inviteDeclineTask?.cancel()
            viewModel.advisoryPrompter.cancelPending()
        }
    }

    private func blockedLeaveComposerAction(viewModel: ConversationViewModel) -> ComposerDisabledAction? {
        guard viewModel.canCancelBlockedLeave else { return nil }
        return ComposerDisabledAction(
            title: BlockedLeavePresentation.cancelAction,
            isEnabled: !viewModel.blockedLeaveCancelInFlight,
            perform: { Task { await viewModel.cancelBlockedLeave() } }
        )
    }

    private func composerReplyPreview(viewModel: ConversationViewModel) -> ComposerReplyPreview? {
        guard let messageIdHex = viewModel.replyTargetMessageIdHex else { return nil }
        guard let record = viewModel.replyingTo ?? viewModel.record(for: messageIdHex) else {
            return ComposerReplyPreview(title: L10n.string("Reply"), body: "")
        }
        return ComposerReplyPreview(
            title: L10n.formatted(
                "Replying to %@",
                viewModel.windowDisplayName(for: record.sender)
            ),
            body: ContentSanitizer.compactSingleLine(
                viewModel.displayBody(of: record),
                maxLength: 100
            ) ?? ""
        )
    }

    /// Leading identity cluster: avatar beside the back chevron, then the
    /// name over the member count or disappearing-message duration. Tapping it
    /// is the single way into the details page for
    /// both direct messages and groups.
    private var conversationHeaderBar: some View {
        let hasAgentSession = viewModel.map { !$0.latestAgentSessions.isEmpty } ?? false
        return ConversationHeaderBar(
            isSelectingMessages: isSelectingMessages,
            onBack: navigateBack,
            onClose: { exitMessageSelection() },
            onAgentControls: hasAgentSession ? {
                dismissKeyboard()
                agentSessionControlsTarget = AgentSessionControlsTarget(agentPubkeyHex: nil)
            } : nil
        ) {
            conversationTitle
        }
    }

    @ViewBuilder
    private var conversationTitle: some View {
        let chrome = conversationChrome
        let revealsAvatars = viewModel?.offersAvatarReveal == true && !isSelectingMessages
        HStack(spacing: 10) {
            if revealsAvatars, let viewModel {
                Button {
                    viewModel.revealAvatars()
                } label: {
                    headerAvatar(viewModel: viewModel, title: chrome.title)
                        .overlay(alignment: .bottomTrailing) { AvatarRevealBadge() }
                }
                .buttonStyle(.plain)
                .accessibilityLabel(L10n.string("Profile and Group Pictures"))
                .accessibilityHint(L10n.string("Tap to load"))
            }
            conversationTitleButton(chrome: chrome, showsAvatar: !revealsAvatars)
        }
    }

    private func headerAvatar(viewModel: ConversationViewModel, title: String) -> some View {
        GroupAvatarBubble(
            groupIdHex: viewModel.group.groupIdHex,
            imageHashHex: viewModel.selectedImageHash,
            seed: viewModel.windowHeader != nil ? viewModel.selectedAvatarSeed
                : initialAvatarSeed ?? viewModel.selectedAvatarSeed,
            title: title,
            pictureURL: viewModel.selectedAvatarURL,
            profileAccountIdHex: viewModel.headerAvatarOwnerAccountIdHex,
            nativeAsset: !viewModel.showsAvatars ? nil
                : (viewModel.windowHeader != nil
                    ? viewModel.windowHeader?.avatarAsset : initialAvatarAsset),
            usesNativeAsset: viewModel.windowHeader != nil || initialAvatarSeed != nil
        )
        .environment(\.requestsAvatars, !viewModel.avatarsHeld)
        .frame(width: 40, height: 40)
    }

    private func conversationTitleButton(chrome: ConversationChromePresentation, showsAvatar: Bool) -> some View {
        Button {
            // The destination renders only once the model exists; a tap in
            // the load window would push an empty page. Selection mode keeps
            // the title visible but inert — the count lives in the action bar.
            guard viewModel != nil, !isSelectingMessages else { return }
            // Resign the composer before pushing so the keyboard animates
            // down first instead of flashing mid-screen during the push.
            dismissKeyboard()
            showDetails = true
        } label: {
            HStack(spacing: 10) {
                if showsAvatar, let viewModel {
                    headerAvatar(viewModel: viewModel, title: chrome.title)
                }
                VStack(alignment: .leading, spacing: 0) {
                    Text(chrome.title)
                        .font(.headline)
                        .lineLimit(1)
                    conversationHeaderSecondary(
                        subtitle: chrome.subtitle,
                        retentionSeconds: viewModel?.group.disappearingMessageSecs ?? chat.disappearingMessageSecs
                    )
                }
            }
            .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .accessibilityHint(isSelectingMessages ? "" : L10n.string("Shows conversation details"))
        // The bar caps the title's text size; a long press shows it at full size.
        .accessibilityShowsLargeContentViewer {
            Text(chrome.title)
        }
    }

    @ViewBuilder
    private func conversationHeaderSecondary(subtitle: String?, retentionSeconds: UInt64) -> some View {
        switch ConversationHeaderSecondary.resolve(
            isRuntimeWarmingUp: appState.isRuntimeWarmingUp,
            subtitle: subtitle,
            retentionSeconds: retentionSeconds
        ) {
        case .connecting:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
                Text(L10n.string("Connecting…"))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
        case .retention(let seconds, let memberSubtitle):
            let duration = GroupRetentionPresentation.label(seconds: seconds)
            let label = memberSubtitle.map { L10n.formatted("%@, Disappearing messages: %@", $0, duration) }
                ?? L10n.formatted("Disappearing messages: %@", duration)
            HStack(spacing: 3) {
                if let memberSubtitle {
                    Text(memberSubtitle)
                    Text(verbatim: "·")
                }
                Image(systemName: MessageExpirationPresentation.systemImage)
                    .font(.system(size: headerTimerIconSize))
                Text(GroupRetentionPresentation.compactLabel(seconds: seconds))
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .lineLimit(1)
            .accessibilityElement(children: .combine)
            .accessibilityLabel(label)
        case .subtitle(let value):
            // No placeholder line when there is no subtitle (direct messages):
            // reserving the space pushes the name off vertical center.
            if let value {
                Text(value)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var conversationChrome: ConversationChromePresentation {
        if let viewModel {
            return ConversationChromePresentation(
                title: viewModel.displayTitle,
                subtitle: viewModel.displaySubtitle
            )
        }
        return .initial(
            chat: chat,
            initialTitle: initialTitle,
            initialMemberCount: initialMemberCount
        )
    }

    private func invitationText(viewModel: ConversationViewModel) -> String {
        ConversationInvitePresentation.invitationText(
            inviterName: viewModel.inviterAccountIdHex.map {
                appState.displayName(forAccountIdHex: $0)
            }
        )
    }

    // MARK: - Timeline

    @ViewBuilder
    private var timeline: some View {
        if let viewModel {
            if ConversationInvitePresentation.shouldShowCenteredPrompt(
                isPending: viewModel.hasPendingInvite,
                hasError: viewModel.error != nil,
                isLoading: viewModel.isLoading,
                timeline: viewModel.timeline
            ) {
                Text(invitationText(viewModel: viewModel))
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(.primary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 36)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .contentShape(.rect)
                    .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
            } else if viewModel.timeline.isEmpty {
                let hasWindow = viewModel.windowHeader != nil
                let loading = viewModel.isLoading
                emptyTimeline(viewModel: viewModel)
                    .onGeometryChange(for: Bool.self) { geometry in
                        ConversationOpenPerformance.localContentVisible(
                            height: geometry.size.height, hasWindow: hasWindow,
                            loading: loading, empty: true, positionSettled: false)
                    } action: { visible in
                        lastMeasuredLocalVisible = visible
                        currentOpenPerformance?.rendered(local: visible, composer: nil, recorder: appState.productAnalytics)
                    }
            } else {
                let concealInitialTimeline = shouldConcealInitialTimelineContent(viewModel: viewModel)
                let showsSenderIdentity = !viewModel.groupDisplay.isDirectMessage
                let searchResultID = viewModel.search.isActive ? viewModel.search.currentMatch?.itemId : nil
                let normalizedSearchQuery = viewModel.search.isActive
                    ? ConversationSearchEngine.normalizedQuery(viewModel.search.query)
                    : nil
                let mediaScope = MessageBubble.MediaOpenScope(viewModel, appState: appState)
                let mediaForwardingContext = forwardingContext(for: viewModel)
                let dayProjection = viewModel.timelineDayHeadings(locale: locale)
                let dateHeadings = dayProjection.headings
                let dayHeaders = dayProjection.headersByID
                let sequence = viewModel.conversationWindow?.revision.sequence ?? 0
                let renderedTailID = viewModel.timeline.last?.id
                let hasWindow = viewModel.windowHeader != nil
                let loading = viewModel.isLoading
                ScrollViewReader { proxy in
                    GeometryReader { outer in
                        ScrollView {
                            VStack(spacing: 0) {
                                LazyVStack(alignment: .leading, spacing: density.metrics.timelineRowSpacing) {
                                    olderTimelineTrigger(viewModel: viewModel)
                                    ForEach(viewModel.timeline) { item in
                                        // One view per message: a lazy stack has to build every
                                        // message to count its views when one can produce several.
                                        let showsUnreadDivider = TimelineUnreadDivider.shouldShow(
                                            before: item,
                                            firstUnreadMessageIdHex: viewModel.visibleUnreadDividerID
                                        )
                                        let cluster = viewModel.clusterAtUnreadBoundary(for: item)
                                        let heading = dayHeaders[item.id]
                                        let origin = viewModel.historyImportBoundary(before: item)
                                        let spacing = density.metrics.timelineHeadingSpacing
                                        VStack(alignment: .leading, spacing: spacing) {
                                            if heading != nil || showsUnreadDivider || origin != nil {
                                                VStack(alignment: .leading, spacing: spacing) {
                                                    if let heading {
                                                        TimelineInlineDateHeader(
                                                            heading: heading,
                                                            isFirst: heading.id == dateHeadings.first?.id,
                                                            viewport: timelineDateViewport
                                                        )
                                                        .opacity(searchResultID == nil ? 1 : ChatBubbleMetrics.dimmedSearchOpacity)
                                                    }
                                                    if showsUnreadDivider {
                                                        UnreadMessagesDivider()
                                                            .opacity(searchResultID == nil ? 1 : ChatBubbleMetrics.dimmedSearchOpacity)
                                                            .id(unreadDividerID(for: viewModel.initialWindowUnreadMessageId ?? ""))
                                                    }
                                                    if let origin {
                                                        HistoryImportDivider(origin: origin)
                                                    }
                                                }
                                            }
                                            row(
                                                for: item,
                                                viewModel: viewModel,
                                                showsSenderIdentity: showsSenderIdentity,
                                                cluster: cluster,
                                                mediaScope: mediaScope,
                                                mediaForwardingContext: mediaForwardingContext,
                                                normalizedSearchQuery: normalizedSearchQuery
                                            )
                                                .background {
                                                    if highlightedMentionRowID == item.id {
                                                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                                                            .fill(Color.accentColor.opacity(0.14))
                                                            .padding(.horizontal, 6)
                                                            .allowsHitTesting(false)
                                                    }
                                                }
                                                .opacity(searchResultID == nil || searchResultID == item.id ? 1 : ChatBubbleMetrics.dimmedSearchOpacity)
                                                .overlay {
                                                    if searchResultID == item.id {
                                                        Color.clear
                                                            .allowsHitTesting(false)
                                                            .onGeometryChange(for: Bool.self) { geometry in
                                                                geometry.size.height > (geometry.bounds(of: .scrollView)?.height ?? .infinity)
                                                            } action: { oversized in
                                                                oversizedSearchResultID = oversized ? item.id : nil
                                                            }
                                                            .onDisappear {
                                                                if oversizedSearchResultID == item.id { oversizedSearchResultID = nil }
                                                            }
                                                    }
                                                }
                                                .background {
                                                    ChatListRowAnchor(groupId: item.id,
                                                        sequence: sequence,
                                                        viewport: conversationViewport)
                                                }
                                                .modifier(TimelineRowVisibilityModifier(
                                                    rowKey: item.rowFrameKey,
                                                    store: timelineVisibility,
                                                    onBecameVisible: {
                                                        settleInitialTimelinePositionIfTargetVisible(viewModel: viewModel)
                                                        markCurrentlyVisibleMessagesRead(viewModel: viewModel)
                                                        clearPassedDownArrowStops(viewModel: viewModel)
                                                        prefetchNearbyMedia(viewModel: viewModel)
                                                        noteTopVisibleRowDay(viewModel: viewModel)
                                                    },
                                                    onBecameHidden: {
                                                        clearPassedDownArrowStops(viewModel: viewModel)
                                                        noteTopVisibleRowDay(viewModel: viewModel)
                                                    },
                                                    onVisibilityChange: { isVisible in
                                                        viewModel.setTimestampRowVisible(item.rowFrameKey, isVisible: isVisible)
                                                    }
                                                ))
                                                .onAppear { finishTimelineJump(reaching: item.id) }
                                        }
                                        .modifier(MessageActionRowStacking())
                                        .padding(.top, heading == nil && cluster.startsCluster
                                            ? density.metrics.timelineClusterSpacing - density.metrics.timelineRowSpacing : 0)
                                    }
                                    newerTimelineTrigger(viewModel: viewModel)
                                    // Keep spacing before the target so it ends at the actual content edge.
                                    ForEach([Self.timelineBottomID], id: \.self) { _ in
                                        timelineBottomSentinel
                                            .padding(.top, BottomInputChromeLayout.timelineComposerSpacing)
                                    }
                                }
                                .scrollTargetLayout()
                                .environment(\.copyMessageLink, MessageLinkCopyAction(presenting: appState))
                            }
                            .padding(.top, 8)
                            // Keep short conversations bottom-aligned by making
                            // their content track the live viewport height as
                            // the keyboard resizes the safe-area bar.
                            .frame(minHeight: max(0, outer.size.height), alignment: .bottom)
                            .background {
                                TimelineKeyboardDismissInstaller(onTap: dismissKeyboard)
                                    .frame(width: 0, height: 0)
                            }
                        }
                        .environment(\.timelinePreviewSearch, viewModel.search)
                        .onChange(of: dateHeadings) { noteTopVisibleRowDay(viewModel: viewModel) }
                        .modifier(TimelinePinnedDateModifier(
                            orderedHeaderIDs: dayProjection.orderedHeaderIDs,
                            headingsByID: dayHeaders,
                            indexByHeaderID: dayProjection.indexByHeaderID,
                            dimsForSearch: searchResultID != nil,
                            viewport: timelineDateViewport
                        ))
                        .overlay(alignment: .bottomTrailing) {
                            floatingTimelineControls(proxy: proxy, viewModel: viewModel)
                        }
                        .opacity(concealInitialTimeline ? 0 : 1)
                        .allowsHitTesting(!concealInitialTimeline)
                        .accessibilityHidden(concealInitialTimeline)
                        .overlay {
                            if concealInitialTimeline {
                                ProgressView()
                            }
                        }
                        // Give SwiftUI a correct first-frame preference. The
                        // semantic initial-position request below still verifies
                        // the bottom sentinel after row layout has completed.
                        .defaultScrollAnchor(.bottom, for: .initialOffset)
                        // Let native layout carry the tail with the keyboard's own transition.
                        .defaultScrollAnchor(TimelineBottomScrollCoordinator.sizeChangeAnchor(
                            didFinishInitialPositioning: isInitialTimelinePositionSettled,
                            userMovedAwayFromBottom: userMovedAwayFromTimelineBottom,
                            isUserScrolling: isUserScrollingTimeline,
                            hasMoreAfter: viewModel.hasMoreAfter,
                            isPaging: viewModel.isAwaitingPageCompletion
                        ), for: .sizeChanges)
                        .modifier(TimelinePositionTask(request: initialPositionRequest) {
                            await Task.yield()
                            guard !Task.isCancelled,
                                  let target = pendingInitialPositionTarget
                            else { return }
                            scrollToInitialTimelineTarget(target, proxy: proxy)
                            appliedInitialPositionGeneration = initialPositionRequest.generation
                            settleInitialTimelinePositionIfTargetVisible(viewModel: viewModel)
                            // A re-aim cancels this. If no callback re-aims or
                            // settles, never leave the timeline hidden behind a spinner.
                            try? await Task.sleep(for: TimelineInitialTargetScrollPolicy.unsettledRevealDelay)
                            guard !Task.isCancelled, isInitialTimelinePositioning,
                                  pendingInitialPositionTarget == target
                            else { return }
                            scrollToInitialTimelineTarget(target, proxy: proxy)
                            settleInitialTimelinePosition(viewModel: viewModel)
                        })
                        .onChange(of: isInitialTimelinePositionSettled) { _, settled in
                            guard settled, TimelineInitialTargetScrollPolicy.shouldReturnFromOverscrollOnSettle(
                                overscrollPastBottom: timelineOverscroll.pastBottom,
                                isUserScrolling: isUserScrollingTimeline
                            ) else { return }
                            scrollTo(Self.timelineBottomID, proxy: proxy, anchor: .bottom)
                        }
                        // Only scroll/bounce when the messages actually exceed
                        // the viewport; with a few messages the timeline stays put.
                        .scrollBounceBehavior(.basedOnSize)
                        .onGeometryChange(for: Bool.self) { geometry in
                            ConversationOpenPerformance.localContentVisible(
                                height: geometry.size.height, hasWindow: hasWindow,
                                loading: loading, empty: false,
                                positionSettled: isInitialTimelinePositionSettled)
                        } action: { visible in
                            lastMeasuredLocalVisible = visible
                            currentOpenPerformance?.rendered(local: visible, composer: nil, recorder: appState.productAnalytics)
                        }
                        .scrollIndicators(.hidden)
                        .compatibleBottomScrollEdgeEffect(soft: true)
                        .scrollDismissesKeyboard(.interactively)
                        .onScrollPhaseChange { oldPhase, phase in
                            // New-message follow requests must not interrupt
                            // native dragging, deceleration, or rubber-banding.
                            isUserScrollingTimeline = TimelineBottomScrollCoordinator.isUserDriven(phase)
                            if phase == .idle, TimelineBottomScrollCoordinator.isUserDriven(oldPhase) {
                                // Reconcile the settled visible set once per gesture,
                                // whichever row-edge callbacks it produced.
                                clearPassedDownArrowStops(viewModel: viewModel, afterUserScroll: true)
                            }
                            if isUserScrollingTimeline {
                                cancelPendingBottomScroll()
                                finishTimelineJump()
                            }
                            if phase == .idle {
                                viewModel.reportConversationViewport(atTail: isMeasuredConversationTail(viewModel),
                                    visibleRowID: conversationViewport.visibleAnchor())
                                if isMeasuredConversationTail(viewModel) { userMovedAwayFromTimelineBottom = false }
                            }
                        }
                        .onPreferenceChange(RowFramesKey.self) { preferences in
                            completePendingActionsPresentationIfMeasured(preferences)
                        }
                        .onScrollTargetVisibilityChange(
                            idType: String.self,
                            threshold: TimelineViewportVisibility.minimumVisibleFraction
                        ) { visibleIDs in
                            timelineTargetVisibility.replace(with: Set(visibleIDs))
                            settleInitialTimelinePositionIfTargetVisible(viewModel: viewModel)
                            if !isInitialTimelinePositioning {
                                reconcileTimelineTailVisibility(viewModel: viewModel)
                            }
                        }
                        .onScrollGeometryChange(for: TimelineTailMeasurement.self) { geometry in
                            TimelineTailMeasurement(
                                lastRowID: renderedTailID,
                                distanceToBottom: TimelineBottom.distanceToBottom(
                                    contentHeight: geometry.contentSize.height,
                                    visibleBottomY: geometry.visibleRect.maxY,
                                    bottomContentInset: geometry.contentInsets.bottom
                                )
                            )
                        } action: { _, measurement in
                            measuredTimelineTail = measurement
                            let atTail = isMeasuredConversationTail(viewModel)
                            if atTail { settleInitialTimelinePositionIfTargetVisible(viewModel: viewModel) }
                            isAtTimelineBottom = atTail
                            if atTail, isInitialTimelinePositionSettled {
                                viewModel.markConversationReadThroughTail()
                                if !isUserScrollingTimeline {
                                    viewModel.reportConversationViewport(atTail: true,
                                        visibleRowID: conversationViewport.visibleAnchor())
                                }
                            }
                            userMovedAwayFromTimelineBottom = TimelineBottom.userMovedAwayState(
                                previous: userMovedAwayFromTimelineBottom,
                                viewportIsPinned: atTail,
                                isUserScrolling: isUserScrollingTimeline,
                                hasMoreAfter: viewModel.hasMoreAfter
                            )
                        }
                        .onScrollGeometryChange(for: CGFloat.self) { geometry in
                            TimelineBottom.overscrollPastBottom(
                                contentHeight: geometry.contentSize.height,
                                visibleBottomY: geometry.visibleRect.maxY,
                                bottomContentInset: geometry.contentInsets.bottom
                            )
                        } action: { _, overscroll in
                            timelineOverscroll.pastBottom = overscroll
                            guard TimelineBottomScrollCoordinator.shouldReturnFromOverscroll(
                                overscrollPastBottom: overscroll,
                                didFinishInitialPositioning: isInitialTimelinePositionSettled,
                                userMovedAwayFromBottom: userMovedAwayFromTimelineBottom,
                                isUserScrolling: isUserScrollingTimeline,
                                hasMoreAfter: viewModel.hasMoreAfter,
                                isPaging: viewModel.isAwaitingPageCompletion
                            ) else { return }
                            scheduleScrollToBottom(proxy: proxy, animated: false, reason: .layoutChange,
                                                   targetID: viewModel.timeline.last?.id)
                        }
                        .onScrollGeometryChange(for: CGFloat.self) { geometry in
                            geometry.contentSize.height
                        } action: { _, _ in
                            if isInitialTimelinePositioning {
                                maintainInitialTimelinePosition(viewModel: viewModel)
                            }
                        }
                        .modifier(TimelinePaginationApproach(
                            edge: .older,
                            isEnabled: canRequestOlderTimelinePage(viewModel: viewModel),
                            retryToken: viewModel.paginationRetryToken
                        ) {
                            requestTimelinePage(.older, viewModel: viewModel)
                        })
                        .modifier(TimelinePaginationApproach(
                            edge: .newer,
                            isEnabled: canRequestNewerTimelinePage(viewModel: viewModel),
                            retryToken: viewModel.paginationRetryToken
                        ) {
                            requestTimelinePage(.newer, viewModel: viewModel)
                        })
                        .onChange(of: viewModel.timeline.last?.id) { _, newId in
                            guard newId != nil else { return }
                            if performInitialScrollIfNeeded(viewModel: viewModel) {
                                return
                            }
                            guard !isInitialTimelinePositioning else { return }
                            if !userMovedAwayFromTimelineBottom, !viewModel.hasMoreAfter,
                               !viewModel.isAwaitingPageCompletion {
                                scheduleScrollToBottom(
                                    proxy: proxy,
                                    animated: true,
                                    reason: .timelineChange,
                                    targetID: newId
                                )
                            }
                        }
                        .onChange(of: composerSendBottomScrollRequest) { _, _ in
                            cancelPendingBottomScroll()
                            scheduleScrollToBottom(
                                proxy: proxy,
                                animated: false,
                                reason: .send,
                                targetID: viewModel.timeline.last?.id
                            )
                        }
                        .task(id: ReactionEmojiCatalogTaskID(scope: viewModel.customEmojiScope,
                                                             generation: viewModel.timelineProjectionGeneration)) {
                            // Coalesce bursts of projection changes before reading reaction artwork.
                            try? await Task.sleep(for: .milliseconds(300))
                            guard !Task.isCancelled else { return }
                            await viewModel.prepareReactionEmojiCatalog()
                        }
                        .onChange(of: viewModel.timelineProjectionGeneration) { _, _ in
                            pruneMessageSelection(viewModel: viewModel)
                            handleTimelineProjectionChange(viewModel: viewModel)
                            reaimTimelineJump(proxy: proxy, viewModel: viewModel)
                        }
                        .onChange(of: viewModel.search.scrollRequest) { _, request in
                            guard let request else { return }
                            scheduleSearchMatchScroll(to: request.itemId, proxy: proxy)
                        }
                        .onChange(of: messageNavigationTarget) { _, target in
                            guard let target else { return }
                            isAtTimelineBottom = false
                            userMovedAwayFromTimelineBottom = true
                            scheduleSearchMatchScroll(to: target.scrollID, rowID: target.rowID,
                                anchor: target.anchor, proxy: proxy)
                            messageNavigationTarget = nil
                        }
                        .onAppear {
                            _ = performInitialScrollIfNeeded(viewModel: viewModel)
                        }
                        .onChange(of: chat.groupIdHex) { _, _ in
                            visitedUnreadMentionIDs.removeAll()
                            clearMentionHighlight()
                        }
                        .onChange(of: appState.activeAccountRef) { _, _ in
                            visitedUnreadMentionIDs.removeAll()
                            clearMentionHighlight()
                        }
                        .onDisappear {
                            cancelPendingBottomScroll()
                            cancelPendingSearchMatchScroll()
                            clearMentionHighlight()
                        }
                    }
                }
            }
        } else {
            ProgressView()
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func emptyTimeline(viewModel: ConversationViewModel) -> some View {
        Group {
            switch ConversationEmptyState.resolve(
                hasError: viewModel.error != nil,
                isLoading: viewModel.isLoading,
                isRuntimeWarmingUp: appState.isRuntimeWarmingUp
            ) {
            case .error:
                ContentUnavailableView {
                    Label("Couldn't load conversation", systemImage: "exclamationmark.triangle")
                } description: {
                    Text(viewModel.error ?? "")
                } actions: {
                    Button("Retry") {
                        Task { await viewModel.start() }
                    }
                    .wnPrimaryButtonStyle()
                    .controlSize(.large)
                }
            case .connecting:
                // The local snapshot hasn't landed yet because the runtime is
                // still warming up; label the wait instead of a bare spinner.
                ContentUnavailableView {
                    Label {
                        Text(L10n.string("Connecting…"))
                    } icon: {
                        ProgressView()
                    }
                }
            case .loading:
                ProgressView()
            case .empty:
                if viewModel.canInviteFromEmptyGroup {
                    ContentUnavailableView {
                        Label("Only you are here", systemImage: "person.2")
                    } description: {
                        Text("Add members to start the conversation.")
                    } actions: {
                        Button {
                            dismissKeyboard()
                            openAddMembersOnDetails = true
                            showDetails = true
                        } label: {
                            Label("Add members", systemImage: "person.badge.plus")
                        }
                        .wnPrimaryButtonStyle()
                        .controlSize(.large)
                    }
                } else {
                    ContentUnavailableView(
                        "No messages yet",
                        systemImage: "bubble.middle.bottom",
                        description: Text("Send the first message to get started.")
                    )
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .contentShape(.rect)
        .simultaneousGesture(TapGesture().onEnded { dismissKeyboard() })
    }

    @ViewBuilder
    private func row(
        for item: TimelineItem,
        viewModel: ConversationViewModel,
        showsSenderIdentity: Bool,
        cluster: MessageClusterPresentation,
        mediaScope: MessageBubble.MediaOpenScope,
        mediaForwardingContext: MediaForwardingContext,
        normalizedSearchQuery: String?
    ) -> some View {
        switch item.kind {
        case .message(let record, let status):
            if let groupSystemText = viewModel.groupSystemDisplayText(for: record) {
                GroupSystemEventRow(text: groupSystemText)
            } else if viewModel.isDeleted(record.messageIdHex) {
                messageBubble(
                    for: item,
                    record: record,
                    status: status,
                    viewModel: viewModel,
                    showsSenderIdentity: showsSenderIdentity,
                    usesSelectionLayout: isSelectingMessages,
                    cluster: cluster,
                    mediaScope: mediaScope,
                    mediaForwardingContext: mediaForwardingContext,
                    normalizedSearchQuery: normalizedSearchQuery
                )
            } else if let agentProjection = viewModel.agentItemProjection(forMessageId: record.messageIdHex) {
                let jumpToStartedBy: (() -> Void)? = {
                    guard let targetId = viewModel.replyTargetMessageId(for: record) else { return nil }
                    return {
                        let origin = DownArrowStopAnchor(
                            messageIdHex: record.messageIdHex,
                            orderKey: viewModel.historyOrderKey(for: record.messageIdHex)
                        )
                        replyOrigin = origin
                        navigateToTimelineMessage(targetId, viewModel: viewModel) {
                            if replyOrigin == origin { replyOrigin = nil }
                        }
                    }
                }()
                let waitingText: String? = {
                    switch agentProjection.body {
                    case .approval:
                        return viewModel.waitingForText(for: agentProjection, isApproval: true)
                    case .question:
                        return viewModel.waitingForText(for: agentProjection, isApproval: false)
                    default:
                        return nil
                    }
                }()
                let subagentSummary = agentProjection.isSubagentTask
                    ? viewModel.subagentThreadSummary(forTaskMessageId: agentProjection.messageIdHex)
                    : nil
                AgentItemRow(
                    projection: agentProjection,
                    timestamp: item.timestamp,
                    formatGeneration: appState.markdownTimestampClock.formatGeneration,
                    senderName: viewModel.windowDisplayName(for: record.sender),
                    showsSenderName: showsSenderIdentity,
                    isTwoPersonChat: viewModel.isTwoPersonChat,
                    canInteract: viewModel.canSendMessages && !isSelectingMessages,
                    pendingRequest: viewModel.agentInteractions.pendingRequest(forItemEventId: agentProjection.messageIdHex),
                    stopPending: viewModel.agentInteractions.isControlDisabled(
                        key: AgentInteractionStore.stopKey(
                            agentPubkeyHex: agentProjection.sender,
                            targetEventIdHex: agentProjection.messageIdHex
                        )
                    ),
                    answeredByName: viewModel.answeredByDisplayName(for: agentProjection),
                    subagentSummary: subagentSummary,
                    pendingSubagentRequests: viewModel.agentInteractions.pendingRequests(for: subagentSummary),
                    onApproveChoice: { choice, target in
                        Task { await viewModel.sendAgentApprovalChoice(choice, for: target) }
                    },
                    onAnswerQuestion: { answers, target, secret, summary in
                        Task {
                            await viewModel.sendAgentQuestionAnswers(
                                answers,
                                for: target,
                                containsSecret: secret,
                                summary: summary
                            )
                        }
                    },
                    onStop: { target in
                        Task {
                            await viewModel.sendAgentInterrupt(
                                agentPubkeyHex: target.sender,
                                targetEventIdHex: target.messageIdHex
                            )
                        }
                    },
                    onOpenSessionControls: { session in
                        dismissKeyboard()
                        agentSessionControlsTarget = AgentSessionControlsTarget(agentPubkeyHex: session.sender)
                    },
                    onOpenSubagentThread: { task in
                        dismissKeyboard()
                        agentSubagentThreadTarget = AgentSubagentThreadTarget(taskMessageIdHex: task.messageIdHex)
                    },
                    onInsertDraftText: { text in
                        insertAgentDraftText(text)
                    },
                    onRecheckPendingStatus: { key in
                        Task { await viewModel.recheckAgentRequestStatus(forKey: key) }
                    },
                    replyPreview: viewModel.replyPreview(for: record),
                    onTapReplyPreview: jumpToStartedBy,
                    canInterrupt: viewModel.canInterruptAgent(agentProjection.sender),
                    waitingForText: waitingText,
                    debugStyle: appState.streamingDebugEnabled ? MessageSemantics.debugStyle(for: record) : nil
                )
                .equatable()
            } else if let agentDisplay = viewModel.agentEventDisplay(for: item) {
                if agentDisplay.kind == .activity {
                    messageBubble(for: item, record: record, status: status, viewModel: viewModel,
                                  showsSenderIdentity: showsSenderIdentity, usesSelectionLayout: isSelectingMessages,
                                  agentActivity: agentDisplay, cluster: cluster, mediaScope: mediaScope,
                                  mediaForwardingContext: mediaForwardingContext, normalizedSearchQuery: normalizedSearchQuery)
                } else {
                    AgentEventRow(
                        senderName: viewModel.windowDisplayName(for: record.sender),
                        display: agentDisplay,
                        debugStyle: appState.streamingDebugEnabled ? MessageSemantics.debugStyle(for: record) : nil
                    )
                }
            } else if record.kind == MessageSemantics.kindAgentActivity {
                AgentEventRow(
                    senderName: viewModel.windowDisplayName(for: record.sender),
                    display: AgentEventPresentation.plainFallbackDisplay(for: record),
                    debugStyle: appState.streamingDebugEnabled ? MessageSemantics.debugStyle(for: record) : nil
                )
            } else {
                agentMessageBubbleRow(
                    for: item,
                    record: record,
                    status: status,
                    viewModel: viewModel,
                    showsSenderIdentity: showsSenderIdentity,
                    cluster: cluster,
                    mediaScope: mediaScope,
                    mediaForwardingContext: mediaForwardingContext,
                    normalizedSearchQuery: normalizedSearchQuery
                )
            }
        case .systemEvent(let event):
            SystemEventRow(event: event)
        }
    }

    private func insertAgentDraftText(_ text: String) {
        guard let updated = AgentDraftInsertion.inserting(
            text,
            into: composer.draft,
            isEditingMessage: composer.editSession != nil
        ) else {
            return
        }
        composer.draft = updated
    }

    @ViewBuilder
    private func agentMessageBubbleRow(
        for item: TimelineItem,
        record: AppMessageRecordFfi,
        status: MessageStatus,
        viewModel: ConversationViewModel,
        showsSenderIdentity: Bool,
        cluster: MessageClusterPresentation,
        mediaScope: MessageBubble.MediaOpenScope,
        mediaForwardingContext: MediaForwardingContext,
        normalizedSearchQuery: String?
    ) -> some View {
        let debugStyle = appState.streamingDebugEnabled
            ? MessageSemantics.debugStyle(for: record)
            : nil
        let allowsActions = debugStyle?.isUserVisibleBubble ?? true
        let interactionsEnabled = !isSelectingMessages
            && !viewModel.search.isActive
            && actionsTarget == nil
            && allowsActions
            && !viewModel.isDeleted(record.messageIdHex)
        let fadesSource = actionsCrossfadeExcerpt || reduceTranscriptMotion
        let hidesSource = actionsTarget?.rowId == item.id
            && (actionsPhase == .presented || (actionsPhase == .returning && !fadesSource))
        let isDeleted = viewModel.isDeleted(record.messageIdHex)
        let canDoubleTapReact = DoubleTapReactionPolicy.canReact(
            interactionsEnabled: interactionsEnabled,
            isNavigating: popTransition.isNavigating,
            offersSendActions: viewModel.offersSendActions,
            messageIdHex: record.messageIdHex,
            status: status,
            isDeleted: isDeleted
        )
        messageBubble(
            for: item,
            record: record,
            status: status,
            viewModel: viewModel,
            showsSenderIdentity: showsSenderIdentity,
            usesSelectionLayout: isSelectingMessages,
            cluster: cluster,
            mediaScope: mediaScope,
            mediaForwardingContext: mediaForwardingContext,
            normalizedSearchQuery: normalizedSearchQuery,
            showMessageActions: allowsActions && !isDeleted && (!record.messageIdHex.isEmpty || status == .failed) ? { surface in
                Haptics.tap()
                beginActionsPresentation(for: record, status: status, rowId: item.id, rowFrameKey: item.rowFrameKey, pressedSurface: surface)
            } : nil,
            onDoubleTapReact: canDoubleTapReact ? {
                performDoubleTapReaction(on: record, status: status, viewModel: viewModel)
            } : nil
        )
        .environment(\.messageActionHoldsEnabled, interactionsEnabled && !popTransition.isNavigating)
        // The live row fades underneath an excerpt. Hold its press state through that fade.
        .environment(\.pressedMessageActionSurface,
                     actionsCrossfadeExcerpt && actionsPhase == .presented && actionsTarget?.rowId == item.id
                        ? actionsTarget?.pressedSurface : nil)
        .environment(\.actionRowMeasurementKey, measuredActionRowFrameKey == item.rowFrameKey ? item.rowFrameKey : nil)
        .replySwipeToReply(
            isEnabled: interactionsEnabled && canReply(to: record, viewModel: viewModel),
            isNavigating: popTransition.isNavigating
        ) {
            beginReply(to: record, viewModel: viewModel)
        }
        .animation(fadesSource ? MessageActionsPresentation.returnAnimation(reduceMotion: reduceTranscriptMotion) : nil) {
            $0.opacity(hidesSource ? 0 : 1)
        }
        .overlay {
            if isSelectingMessages {
                let selected = selectedMessageIds.contains(record.messageIdHex)
                ZStack(alignment: .leading) {
                    Color.clear
                    Image(systemName: selected ? "checkmark.circle.fill" : "circle")
                        .font(.title3)
                        .foregroundStyle(
                            selected
                                ? WNNeutralAccent.color(for: colorScheme)
                                : Color.secondary
                        )
                        .frame(width: Self.selectionIndicatorSize, height: Self.selectionIndicatorSize)
                }
                .transition(.move(edge: .leading).combined(with: .opacity))
                .contentShape(.rect)
                .onTapGesture { toggleMessageSelection(record.messageIdHex) }
                .accessibilityElement()
                .accessibilityLabel(
                    selected
                        ? L10n.string("Deselect message")
                        : L10n.string("Select message")
                )
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .animation(reduceTranscriptMotion ? nil : .easeInOut(duration: 0.2), value: isSelectingMessages)
        .background {
            if allowsActions, measuredActionRowFrameKey == item.rowFrameKey {
                GeometryReader { geo in
                    Color.clear.preference(
                        key: RowFramesKey.self,
                        value: [
                            RowFramePreference(
                                key: item.rowFrameKey,
                                frame: geo.frame(in: .global)
                            )
                        ]
                    )
                }
            }
        }
        .accessibilityActions {
            if interactionsEnabled {
                Button("Show actions") {
                    beginActionsPresentation(
                        for: record,
                        status: status,
                        rowId: item.id,
                        rowFrameKey: item.rowFrameKey
                    )
                }
                if canReply(to: record, viewModel: viewModel) {
                    Button("Reply") { beginReply(to: record, viewModel: viewModel) }
                }
                if canDoubleTapReact {
                    let reaction = appearance.doubleTapReaction
                    let action = DoubleTapReactionPolicy.accessibilityAction(
                        for: reaction,
                        reactions: viewModel.reactions(for: record.messageIdHex),
                        omittedKinds: viewModel.windowReactions[record.messageIdHex]?.omittedKinds ?? 0
                    )
                    let label: String = switch action {
                    case .add:
                        L10n.formatted("React with %@", reaction)
                    case .remove:
                        L10n.formatted("Remove reaction %@", reaction)
                    case .showDetails:
                        L10n.string("Reactions")
                    }
                    Button(label) {
                        performDoubleTapReaction(on: record, status: status, viewModel: viewModel)
                    }
                }
                if MessagePreview.canCopyFromMessageMenu(record) {
                    Button("Copy") {
                        SensitiveClipboard.copyLocalOnly(viewModel.copyBody(of: record))
                        Haptics.tap()
                    }
                }
            }
        }
        .messageLinkCopyAccessibilityActions(
            interactionsEnabled ? viewModel.messageLinkCopyActions(for: item) : [],
            appState: appState
        )
    }

    private func handleReactionTap(_ tapped: ConversationViewModel.ReactionTally, on record: AppMessageRecordFfi,
                                   viewModel: ConversationViewModel) async {
        let id = record.messageIdHex
        let emoji = tapped.emoji
        let current = viewModel.reactions(for: id)
        guard viewModel.canSendMessages, !isSelectingMessages, !viewModel.search.isActive,
              current.contains(where: { $0.emoji == emoji && $0.mine == tapped.mine && $0.reactionMessageIdHex == tapped.reactionMessageIdHex }) else { return }

        let action = ReactionPillPresentation.tapAction(for: tapped, in: current,
            omittedKinds: viewModel.windowReactions[id]?.omittedKinds ?? 0) { shortcode in
            viewModel.canRepeatReaction(shortcode, reactionID: tapped.reactionMessageIdHex)
        }
        guard action == .toggle else {
            reactionDetailsTarget = ReactionDetailsTarget(record: record, initialEmoji: emoji)
            return
        }
        if !tapped.mine && CustomEmojiShortcode(reactionContent: emoji) == nil { appState.addRecentReaction(emoji) }
        pendingMessageActions.supersedeReaction(emoji, messageIdHex: id)
        await viewModel.toggleReaction(emoji, on: record)
    }

    private func handlePickedReaction(_ emoji: String, on record: AppMessageRecordFfi, viewModel: ConversationViewModel,
                                      beforeToggle: (ReactionDetailsTarget?) -> Void) async {
        let id = record.messageIdHex
        let current = viewModel.reactions(for: id)
        let mine = current.contains { $0.emoji == emoji && $0.mine }
        // Unreact removes every one of this account's reactions on the message.
        if mine && !ReactionPillPresentation.canRemoveIndividually(emoji, from: current, omittedKinds: viewModel.windowReactions[id]?.omittedKinds ?? 0) {
            beforeToggle(ReactionDetailsTarget(record: record, initialEmoji: emoji))
            return
        }
        beforeToggle(nil)
        if !mine && CustomEmojiShortcode(reactionContent: emoji) == nil { appState.addRecentReaction(emoji) }
        await viewModel.toggleReaction(emoji, on: record)
    }

    private func performDoubleTapReaction(
        on record: AppMessageRecordFfi,
        status: MessageStatus,
        viewModel: ConversationViewModel
    ) {
        guard !popTransition.isNavigating else { return }
        let emoji = appearance.doubleTapReaction
        if queueReactionIfNotReady(emoji, on: record, status: status, viewModel: viewModel) {
            Haptics.tap()
            return
        }
        Task { @MainActor in
            await handlePickedReaction(emoji, on: record, viewModel: viewModel) { details in
                if let details { reactionDetailsTarget = details }
            }
        }
    }

    private func longMessageReader(_ target: LongMessageTarget) -> some View {
        Group {
            if let viewModel, ObjectIdentifier(viewModel) == target.modelID,
               appState.activeAccountRef == target.accountRef, appState.runtimeGeneration == target.runtimeGeneration,
               let message = viewModel.readerMessage(rowID: target.rowID, messageID: target.messageID) {
                messageBubble(for: message.item, record: message.record, status: message.status, viewModel: viewModel,
                              showsSenderIdentity: false, usesSelectionLayout: false, displaysReader: true)
            } else {
                ScrollView { Text(L10n.string("Message unavailable")).foregroundStyle(.secondary).padding() }
            }
        }
        .navigationTitle(L10n.string("Message"))
        .navigationBarTitleDisplayMode(.inline)
    }

    private func messageBubble(
        for item: TimelineItem,
        record: AppMessageRecordFfi,
        status: MessageStatus,
        viewModel: ConversationViewModel,
        showsSenderIdentity: Bool,
        usesSelectionLayout: Bool,
        agentActivity: AgentEventPresentation.Display? = nil,
        displaysReader: Bool = false,
        cluster: MessageClusterPresentation? = nil,
        mediaScope: MessageBubble.MediaOpenScope? = nil,
        mediaForwardingContext: MediaForwardingContext? = nil,
        normalizedSearchQuery: String? = nil,
        showMessageActions: ((MessageActionSurface) -> Void)? = nil,
        onDoubleTapReact: (() -> Void)? = nil
    ) -> some View {
        let debugStyle = appState.streamingDebugEnabled
            ? MessageSemantics.debugStyle(for: record)
            : nil
        var cluster = cluster ?? viewModel.clusterAtUnreadBoundary(for: item)
        if usesSelectionLayout {
            cluster.reservesIdentityLane = false
            cluster.showsAvatar = false
        }
        let selectionInset = viewModel.isMessageMine(record) ? Self.selectionIndicatorSize : Self.receivedSelectionInset
        let incompleteMarkdown = viewModel.timelineStore.markdownProjections.isTruncated(for: item)
        let mediaScope = mediaScope ?? MessageBubble.MediaOpenScope(viewModel, appState: appState)
        let customEmoji = viewModel.customEmoji(for: item)
        let mediaItems = viewModel.mediaItems(for: item, customEmoji: customEmoji)
        let canReact = viewModel.canSendMessages && !isSelectingMessages && !viewModel.search.isActive && !record.messageIdHex.isEmpty
        return MessageBubble(
            record: record,
            status: status,
            showMessageActions: showMessageActions,
            onDoubleTapReact: onDoubleTapReact,
            debugStyle: debugStyle,
            isDeleted: viewModel.isDeleted(record.messageIdHex),
            deletionSource: viewModel.timelineStore.deletedProjections.source(for: record.messageIdHex),
            isEdited: viewModel.isEdited(record.messageIdHex),
            hasReports: viewModel.hasReports(record.messageIdHex),
            agentActivity: agentActivity,
            isAgentCommentary: MessageSemantics.isAgentCommentary(tags: record.tags),
            clusterPresentation: cluster,
            showsSenderIdentity: showsSenderIdentity,
            replyPreview: viewModel.replyPreview(for: record),
            mediaItems: mediaItems,
            voiceTranscript: voiceTranscriptDisplay(for: record, in: viewModel),
            readingSpeech: speech.readingID == record.messageIdHex ? speech : nil,
            customEmoji: customEmoji,
            markdownBlocks: viewModel.markdownDisplayBlocks(for: item),
            markdownContainsTimestamps: viewModel.timelineStore.markdownProjections.containsTimestamps(for: item),
            allowsLinkPreviews: !viewModel.hasPendingInvite,
            incompleteMarkdown: incompleteMarkdown,
            poll: viewModel.poll(for: record.messageIdHex),
            onPollVote: viewModel.canVoteInPolls && status != .sending && status != .failed
                ? { optionId in Task { await viewModel.votePoll(option: optionId, on: record) } }
                : nil,
            onViewPollVotes: isSelectingMessages ? nil : { openPollVotes(for: record, viewModel: viewModel) },
            reactions: viewModel.reactions(for: record.messageIdHex),
            omittedReactionKinds: viewModel.windowReactions[record.messageIdHex]?.omittedKinds ?? 0,
            projectedReactionTotal: viewModel.windowReactions[record.messageIdHex]?.totalCount,
            identityName: viewModel.windowDisplayName,
            identityAvatar: viewModel.windowAvatarURL,
            identityAvatarAsset: viewModel.identityAvatarAsset(for:),
            onTapReaction: canReact ? { tally in
                Task { await handleReactionTap(tally, on: record, viewModel: viewModel) }
            } : nil,
            onOpenReactionPicker: canReact ? {
                Haptics.tap()
                emojiPickerTarget = ActionsTarget(record: record, status: status)
            } : nil,
            onShowReactionDetails: { emoji in
                reactionDetailsTarget = ReactionDetailsTarget(
                    record: record,
                    initialEmoji: emoji
                )
            },
            onReplyPreviewTap: {
                guard let targetId = viewModel.replyTargetMessageId(for: record) else { return }
                let origin = DownArrowStopAnchor(messageIdHex: record.messageIdHex,
                    orderKey: viewModel.historyOrderKey(for: record.messageIdHex))
                replyOrigin = origin
                navigateToTimelineMessage(targetId, viewModel: viewModel) {
                    // No jump happened, so there is nothing to return from.
                    if replyOrigin == origin { replyOrigin = nil }
                }
            },
            onLoadMedia: mediaLoader(for: viewModel, documentRowID: item.id),
            mediaOpenScope: mediaScope,
            onOpenTranscriptMedia: { media, data in
                let target = TranscriptMediaTarget(item: media, scope: mediaScope, initialData: data, row: item, media: mediaItems)
                openTranscriptMedia(target, rowID: item.id, in: viewModel)
            },
            mediaForwardingContext: mediaForwardingContext ?? forwardingContext(for: viewModel),
            onGoToMessage: { messageIdHex in
                navigateToTimelineMessage(messageIdHex, viewModel: viewModel)
            },
            onViewEditHistory: viewModel.hasEditHistory(record.messageIdHex)
                ? { editHistoryTarget = ActionsTarget(record: record, status: status) }
                : nil,
            onFailedTap: status == .failed
                ? { failedSendTarget = FailedSendTarget(rowId: item.id) }
                : nil,
            onSenderAvatarTap: isSelectingMessages || viewModel.search.isActive
                ? nil
                : { senderProfileTarget = SenderProfileTarget(senderAccountIdHex: record.sender) },
            displaysReader: displaysReader,
            isBodyExpanded: viewModel.expandedBodies.contains(rowID: item.id, messageID: record.messageIdHex),
            onExpandBody: {
                if incompleteMarkdown || TranscriptMessagePreview.requiresReader(record.plaintext) {
                    longMessageTarget = LongMessageTarget(accountRef: appState.activeAccountRef, runtimeGeneration: appState.runtimeGeneration,
                                                          modelID: ObjectIdentifier(viewModel), rowID: item.id,
                                                          messageID: record.messageIdHex)
                } else {
                    cancelPendingBottomScroll()
                    userMovedAwayFromTimelineBottom = true
                    viewModel.reportConversationViewport(atTail: false, visibleRowID: conversationViewport.visibleAnchor())
                    viewModel.expandBody(rowID: item.id, messageID: record.messageIdHex)
                }
            }
        )
        .refreshingAttachments(on: AttachmentPresentationState.shared.revision)
        .padding(.leading, usesSelectionLayout ? selectionInset : 0)
        .environment(\.timelineSearchQuery, viewModel.search.isActive && viewModel.search.matchingItemIDs.contains(item.id)
            ? (normalizedSearchQuery ?? ConversationSearchEngine.normalizedQuery(viewModel.search.query)) : nil)
        .environment(\.customEmojiStore, viewModel.customEmojiStore)
        .environment(\.stickerAssets, viewModel.stickerAssets)
        .environment(\.stickerLibrary, viewModel.stickerLibrary)
        .environment(\.mediaUploadProgress, viewModel.composer.uploadProgress)
        .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
        .environment(\.requestsAvatars, !viewModel.avatarsHeld)
    }

    private var timelineBottomSentinel: some View {
        Color.clear
            .frame(height: 1)
            .id(Self.timelineBottomID)
    }

    @ViewBuilder
    private func olderTimelineTrigger(viewModel: ConversationViewModel) -> some View {
        if viewModel.hasMoreBefore || viewModel.isLoadingOlder {
            HStack {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                    .opacity(viewModel.isLoadingOlder ? 1 : 0.01)
                Spacer()
            }
            .frame(height: 28)
            .modifier(TimelinePaginationVisibility(
                isEnabled: canRequestOlderTimelinePage(viewModel: viewModel),
                retryToken: viewModel.paginationRetryToken
            ) {
                requestTimelinePage(.older, viewModel: viewModel)
            })
        }
    }

    @ViewBuilder
    private func newerTimelineTrigger(viewModel: ConversationViewModel) -> some View {
        if viewModel.hasMoreAfter || viewModel.isLoadingNewer {
            HStack {
                Spacer()
                ProgressView()
                    .controlSize(.small)
                    .opacity(viewModel.isLoadingNewer ? 1 : 0.01)
                Spacer()
            }
            .frame(height: viewModel.isLoadingNewer ? 28 : 1)
            .clipped()
            .modifier(TimelinePaginationVisibility(
                isEnabled: canRequestNewerTimelinePage(viewModel: viewModel),
                retryToken: viewModel.paginationRetryToken
            ) {
                requestTimelinePage(.newer, viewModel: viewModel)
            })
        }
    }

    private func canRequestOlderTimelinePage(viewModel: ConversationViewModel) -> Bool {
        isInitialTimelinePositionSettled && viewModel.hasMoreBefore && !viewModel.isLoadingOlder
            && !viewModel.isAwaitingPageCompletion && !isNavigatingTimeline
    }

    private func canRequestNewerTimelinePage(viewModel: ConversationViewModel) -> Bool {
        isInitialTimelinePositionSettled && viewModel.hasMoreAfter && !viewModel.isLoadingNewer
            && !viewModel.isAwaitingPageCompletion && !isNavigatingTimeline
    }

    private func requestTimelinePage(_ edge: TimelinePaginationApproach.Edge, viewModel: ConversationViewModel) {
        if let row = conversationViewport.visibleAnchor(), let id = viewModel.protocolID(forDisplayID: row) {
            viewModel.setVisibleConversationAnchor(id)
        }
        Task {
            switch edge {
            case .older: await viewModel.loadOlderTimelinePage()
            case .newer: await viewModel.loadNewerTimelinePage()
            }
        }
    }

    @ViewBuilder
    private func floatingTimelineControls(proxy: ScrollViewProxy, viewModel: ConversationViewModel) -> some View {
        VStack(alignment: .trailing, spacing: 10) {
            unreadMentionJumpChip(viewModel: viewModel)
            scrollToBottomButton(proxy: proxy, viewModel: viewModel)
        }
        .padding(.trailing, ChatBubbleMetrics.timelineMargin)
        .padding(.bottom, 10)
    }

    private struct UnreadMentionChipSurface: ViewModifier {
        func body(content: Content) -> some View {
            if #available(iOS 26.0, *) {
                content.compatibleInputCapsuleChrome()
            } else {
                content.wnLiftedChrome(in: Capsule())
            }
        }
    }

    @ViewBuilder
    private func unreadMentionJumpChip(viewModel: ConversationViewModel) -> some View {
        let unreadMentions = (isSelectingMessages || viewModel.search.isActive)
            ? []
            : viewModel.unreadMentionMessageIDs(excluding: visitedUnreadMentionIDs)
        if let nextMentionID = unreadMentions.first {
            let count = UInt64(unreadMentions.count)
            Button {
                Haptics.tap()
                jumpToNextUnreadMention(nextMentionID, viewModel: viewModel)
            } label: {
                HStack(spacing: 4) {
                    Text(verbatim: "@")
                        .font(.body.weight(.semibold))
                    Text(verbatim: UnreadCountBadge.label(for: count))
                        .font(.subheadline.weight(.semibold).monospacedDigit())
                }
                .foregroundStyle(.primary)
                .padding(.horizontal, 12)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Capsule())
                .modifier(UnreadMentionChipSurface())
            }
            .buttonStyle(.plain)
            .wnChromeDynamicType()
            .accessibilityLabel(L10n.plural("%llu unread mentions", count))
            .accessibilityHint(L10n.string("Jumps to the oldest unread mention"))
            .transition(reduceTranscriptMotion ? .opacity : .scale(scale: 0.9).combined(with: .opacity))
        }
    }

    private func jumpToNextUnreadMention(_ messageIdHex: String, viewModel: ConversationViewModel) {
        visitedUnreadMentionIDs.insert(messageIdHex)
        navigateToTimelineMessage(messageIdHex, viewModel: viewModel, onUnavailable: {
            visitedUnreadMentionIDs.remove(messageIdHex)
            clearMentionHighlight()
        })
        highlightMentionRow(viewModel.displayID(for: messageIdHex))
    }

    private func highlightMentionRow(_ rowID: String) {
        mentionHighlightClearTask?.cancel()
        if reduceTranscriptMotion {
            highlightedMentionRowID = rowID
        } else {
            withAnimation(.easeOut(duration: 0.2)) {
                highlightedMentionRowID = rowID
            }
        }
        mentionHighlightClearTask = Task { @MainActor in
            do {
                try await Task.sleep(for: .milliseconds(1_600))
            } catch {
                return
            }
            guard !Task.isCancelled, highlightedMentionRowID == rowID else { return }
            if reduceTranscriptMotion {
                highlightedMentionRowID = nil
            } else {
                withAnimation(.easeInOut(duration: 0.3)) {
                    highlightedMentionRowID = nil
                }
            }
            mentionHighlightClearTask = nil
        }
    }

    private func clearMentionHighlight() {
        mentionHighlightClearTask?.cancel()
        mentionHighlightClearTask = nil
        highlightedMentionRowID = nil
    }

    @ViewBuilder
    private func scrollToBottomButton(proxy: ScrollViewProxy, viewModel: ConversationViewModel) -> some View {
        if TimelineBottom.shouldShowScrollToBottomControl(
            userMovedAwayFromBottom: userMovedAwayFromTimelineBottom,
            hasMoreAfter: viewModel.hasMoreAfter,
            isAtBottom: isAtTimelineBottom
        ) {
            WNIconButton(title: "Scroll down", systemImage: "arrow.down") {
                Haptics.tap()
                handleDownArrowTap(proxy: proxy, viewModel: viewModel)
            }
            .accessibilityLabel("Scroll down")
            .transition(.scale(scale: 0.9).combined(with: .opacity))
        }
    }

    private func scrollToBottom(proxy: ScrollViewProxy, animated: Bool) {
        userMovedAwayFromTimelineBottom = false
        if animated {
            withAnimation(.smooth(duration: 0.2)) {
                proxy.scrollTo(Self.timelineBottomID, anchor: .bottom)
            }
        } else {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) {
                proxy.scrollTo(Self.timelineBottomID, anchor: .bottom)
            }
        }
    }

    private func scheduleScrollToBottom(
        proxy: ScrollViewProxy,
        animated: Bool,
        reason: TimelineBottomScrollReason,
        targetID: String? = nil
    ) {
        if TimelineInitialTargetScrollPolicy.shouldSuppressBottomScroll(
            hasPositionIntent: didRequestInitialTimelinePosition || initialTargetMessageIdHex != nil,
            didFinishPositioning: isInitialTimelinePositionSettled,
            reason: reason
        ) {
            return
        }
        guard TimelineBottomScrollCoordinator.shouldExecute(
            reason: reason,
            isUserScrolling: isUserScrollingTimeline,
            userMovedAwayFromBottom: userMovedAwayFromTimelineBottom,
            hasMoreAfter: viewModel?.hasMoreAfter ?? true,
            isPaging: viewModel?.isAwaitingPageCompletion ?? true
        ) else {
            return
        }

        if reason == .timelineChange,
           TimelineBottomScrollCoordinator.shouldSkipTimelineChangeScroll(
               lastAutomaticTargetID: lastAutomaticBottomScrollTargetID,
               nextTargetID: targetID
           ) {
            return
        }

        let request = TimelineBottomScrollRequest(
            animated: animated,
            reason: reason,
            targetID: targetID
        )
        pendingBottomScrollRequest = TimelineBottomScrollCoordinator.coalesced(
            pendingBottomScrollRequest,
            with: request
        )
        pendingBottomScrollTask?.cancel()
        pendingBottomScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else { return }
            guard let request = pendingBottomScrollRequest else { return }
            pendingBottomScrollRequest = nil
            pendingBottomScrollTask = nil
            guard TimelineBottomScrollCoordinator.shouldExecute(
                reason: request.reason,
                isUserScrolling: isUserScrollingTimeline,
                userMovedAwayFromBottom: userMovedAwayFromTimelineBottom,
                hasMoreAfter: viewModel?.hasMoreAfter ?? true,
                isPaging: viewModel?.isAwaitingPageCompletion ?? true
            ) else { return }
            scrollToBottom(proxy: proxy, animated: request.animated)
            lastAutomaticBottomScrollTargetID = request.targetID
        }
    }

    private func cancelPendingBottomScroll() {
        pendingBottomScrollTask?.cancel()
        pendingBottomScrollTask = nil
        pendingBottomScrollRequest = nil
    }

    private func jumpToBottom(proxy: ScrollViewProxy) {
        // Keep the button as one animated scroll, but defer it through the same
        // coalescer as automatic follow-ups so it doesn't stack in the current
        // SwiftUI transaction (#44, #161).
        cancelPendingBottomScroll()
        Task {
            await viewModel?.returnConversationToLatest()
            scheduleScrollToBottom(proxy: proxy, animated: true, reason: .buttonTap,
                targetID: viewModel?.timeline.last?.id)
        }
    }

    private func handleDownArrowTap(proxy: ScrollViewProxy, viewModel: ConversationViewModel) {
        let stops = downArrowStops(viewModel: viewModel)
        // Choosing any destination retires the reply origin: it is either the
        // destination or was not ahead, and a later jump may drop its row.
        replyOrigin = nil
        let destination = TimelineDownArrowPolicy.destination(
            replyOrigin: stops.replyOrigin, firstUnread: stops.firstUnread)
        if TimelineDownArrowPolicy.consumesFirstUnread(destination) {
            didPassFirstUnread = true
        } else {
            didSeeFirstUnreadOnScreenOrAhead = false
        }
        switch destination {
        case .replyOrigin(let messageIdHex):
            navigateToTimelineMessage(messageIdHex, viewModel: viewModel)
        case .firstUnread(let messageIdHex):
            navigateToTimelineMessage(messageIdHex, viewModel: viewModel, landsOnUnreadDivider: true)
        case .latest:
            messageNavigationTask?.cancel()
            isAtTimelineBottom = TimelineBottom.pinnedStateAfterScrollButtonTap(
                currentIsPinned: isAtTimelineBottom)
            jumpToBottom(proxy: proxy)
        }
    }

    /// The unread divider is a stop only while it is shown and not yet passed.
    private func firstUnreadStopMessageId(viewModel: ConversationViewModel) -> String? {
        guard !didPassFirstUnread, !viewModel.suppressesInitialUnreadDivider else { return nil }
        return viewModel.initialWindowUnreadMessageId.flatMap { $0.isEmpty ? nil : $0 }
    }

    private func downArrowStops(
        viewModel: ConversationViewModel
    ) -> (replyOrigin: TimelineDownArrowPolicy.Stop?, firstUnread: TimelineDownArrowPolicy.Stop?) {
        let unreadId = firstUnreadStopMessageId(viewModel: viewModel)
        guard replyOrigin != nil || unreadId != nil else { return (nil, nil) }
        if let unreadId, let key = viewModel.historyOrderKey(for: unreadId) {
            firstUnreadOrderKey = key
        }
        let visible = viewModel.timelineStore.visibleIndexRange(forRowFrameKeys: timelineVisibility.visibleRowKeys)
        // The window page alone: local sends kept beside it sit at the
        // optimistic head and would stretch the range over a dropped newer row.
        let loadedOrderKeys = viewModel.loadedOrderKeys
        func stop(_ messageIdHex: String?, orderKey: TimelineHistoryOrderKey?) -> TimelineDownArrowPolicy.Stop? {
            guard let messageIdHex else { return nil }
            let index = viewModel.timelineStore.timelineIndex(forMessageIdHex: messageIdHex)
            return TimelineDownArrowPolicy.Stop(
                messageIdHex: messageIdHex,
                placement: TimelineDownArrowStopPlacement.of(
                    targetIndex: index,
                    visibleIndices: visible,
                    orderKey: orderKey,
                    loadedOrderKeys: loadedOrderKeys,
                    hasMoreAfter: viewModel.hasMoreAfter
                )
            )
        }
        return (
            stop(replyOrigin?.messageIdHex, orderKey: replyOrigin?.orderKey),
            stop(unreadId, orderKey: firstUnreadOrderKey)
        )
    }

    /// Scrolling past a stop on one's own retires it, so a later tap moves on.
    private func clearPassedDownArrowStops(viewModel: ConversationViewModel, afterUserScroll: Bool = false) {
        guard TimelineDownArrowPolicy.mayRetirePassedStops(
            isInitialPositionSettled: isInitialTimelinePositionSettled,
            isUserScrolling: isUserScrollingTimeline || afterUserScroll
        ) else { return }
        let stops = downArrowStops(viewModel: viewModel)
        if stops.replyOrigin?.placement.isPassed == true {
            replyOrigin = nil
        }
        if let firstUnread = stops.firstUnread {
            if TimelineDownArrowPolicy.hasPassed(firstUnread.placement,
                                                 wasOnScreenOrAhead: didSeeFirstUnreadOnScreenOrAhead) {
                didPassFirstUnread = true
            }
            noteFirstUnreadPlacement(firstUnread)
        }
    }

    private func noteFirstUnreadPlacement(_ stop: TimelineDownArrowPolicy.Stop?) {
        if stop?.placement.isOnScreenOrAhead == true, !didSeeFirstUnreadOnScreenOrAhead {
            didSeeFirstUnreadOnScreenOrAhead = true
        }
    }

    private func performInitialScrollIfNeeded(viewModel: ConversationViewModel) -> Bool {
        guard !didRequestInitialTimelinePosition else { return false }
        if viewModel.openingTargetUnavailable {
            requestInitialTimelinePosition(.latest(id: Self.timelineBottomID), viewModel: viewModel)
            appState.present(.warning(L10n.string("Original message is no longer available")))
            return true
        }
        guard let snapshot = viewModel.conversationWindow else { return true }
        if let id = viewModel.windowAnchorMessageId,
           let itemId = timelineItemId(forMessageIdHex: id, viewModel: viewModel),
           snapshot.anchor.kind == .firstUnread || viewModel.openingMessageId != nil {
            requestInitialTimelinePosition(.item(id: itemId, anchor: .top), viewModel: viewModel)
        } else {
            requestInitialTimelinePosition(.latest(id: Self.timelineBottomID), viewModel: viewModel)
        }
        return true
    }

    private func handleTimelineProjectionChange(viewModel: ConversationViewModel) {
        guard !viewModel.timeline.isEmpty else { return }
        if performInitialScrollIfNeeded(viewModel: viewModel) { return }
        guard !isInitialTimelinePositioning else {
            maintainInitialTimelinePosition(viewModel: viewModel)
            return
        }
        // The event that says Marmot now has a durable row for the tail. A
        // just-sent message's mark can be rejected before this lands, and the
        // `timeline.last?.id` handler can't cover it: the optimistic row keeps
        // its temp id until Marmot mirrors it, and on `.published` the id
        // changes before Marmot will accept the mark.
        // A page that just landed put new rows beside the ones on screen.
        prefetchNearbyMedia(viewModel: viewModel)
        guard !userMovedAwayFromTimelineBottom, isInitialTimelinePositionSettled else { return }
        viewModel.markConversationReadThroughTail()
    }

    private func requestInitialTimelinePosition(
        _ target: TimelineInitialPositionTarget,
        viewModel: ConversationViewModel
    ) {
        cancelPendingBottomScroll()
        didRequestInitialTimelinePosition = true
        isAtTimelineBottom = target.isBottom
        userMovedAwayFromTimelineBottom = !target.isBottom
        isInitialTimelinePositionSettled = false
        appliedInitialPositionGeneration = nil
        pendingInitialPositionTarget = target
        initialPositionRequest.generation &+= 1
    }

    private func maintainInitialTimelinePosition(viewModel: ConversationViewModel) {
        guard let target = pendingInitialPositionTarget else { return }
        guard TimelineInitialTargetScrollPolicy.isTargetInTimeline(
            target, timelineIDs: viewModel.timeline.lazy.map(\.id)
        ) else {
            if let openingMessageId = viewModel.openingMessageId {
                redirectInitialTimelinePosition(toMessageIdHex: openingMessageId, viewModel: viewModel)
            } else {
                didRequestInitialTimelinePosition = false
                _ = performInitialScrollIfNeeded(viewModel: viewModel)
            }
            return
        }
        if TimelineInitialTargetScrollPolicy.shouldSettle(
            target: target,
            visibleTargetIDs: onScreenInitialTargetIDs(viewModel: viewModel),
            didApplyRequestedPosition: didApplyRequestedInitialPosition
        ) {
            settleInitialTimelinePosition(viewModel: viewModel)
        } else {
            initialPositionRequest.generation &+= 1
        }
    }

    private func scrollToInitialTimelineTarget(
        _ target: TimelineInitialPositionTarget,
        proxy: ScrollViewProxy
    ) {
        switch target {
        case .item(let id, let anchor):
            proxy.scrollTo(id, anchor: anchor.unitPoint)
        case .latest(let id):
            proxy.scrollTo(id, anchor: .bottom)
        }
    }

    private func onScreenInitialTargetIDs(viewModel: ConversationViewModel) -> Set<String> {
        TimelineInitialTargetScrollPolicy.onScreenTargetIDs(
            scrollTargetIDs: timelineTargetVisibility.visibleTargetIDs,
            visibleRowKeys: timelineVisibility.visibleRowKeys,
            isMeasuredTail: isMeasuredConversationTail(viewModel),
            bottomSentinelID: Self.timelineBottomID
        )
    }

    private var didApplyRequestedInitialPosition: Bool {
        appliedInitialPositionGeneration == initialPositionRequest.generation
    }

    private var isInitialTimelinePositioning: Bool {
        TimelineInitialTargetScrollPolicy.isPositioning(
            hasPositionIntent: didRequestInitialTimelinePosition || initialTargetMessageIdHex != nil,
            didFinishPositioning: isInitialTimelinePositionSettled
        )
    }

    private func shouldConcealInitialTimelineContent(viewModel: ConversationViewModel) -> Bool {
        TimelineInitialScroll.shouldConcealContent(
            hasItems: !viewModel.timeline.isEmpty,
            didFinishInitialPositioning: isInitialTimelinePositionSettled
        )
    }

    private func settleInitialTimelinePositionIfTargetVisible(viewModel: ConversationViewModel) {
        guard TimelineInitialTargetScrollPolicy.shouldSettle(
            target: pendingInitialPositionTarget,
            visibleTargetIDs: onScreenInitialTargetIDs(viewModel: viewModel),
            didApplyRequestedPosition: didApplyRequestedInitialPosition
        ) else { return }
        settleInitialTimelinePosition(viewModel: viewModel)
    }

    private func timelineItemId(forMessageIdHex messageIdHex: String, viewModel: ConversationViewModel) -> String? {
        viewModel.timeline.first { item in
            guard case .message(let record, _) = item.kind else { return false }
            return record.messageIdHex == messageIdHex
        }?.id
    }

    private func initialTargetItemId(viewModel: ConversationViewModel) -> String? {
        guard let initialTargetMessageIdHex,
              timelineItemId(forMessageIdHex: initialTargetMessageIdHex, viewModel: viewModel) != nil
        else { return nil }
        if initialTargetMessageIdHex == initialUnreadMessageIdHex {
            return unreadDividerID(for: initialTargetMessageIdHex)
        }
        return timelineItemId(forMessageIdHex: initialTargetMessageIdHex, viewModel: viewModel)
    }

    private func unreadDividerID(for messageIdHex: String) -> String {
        "unread:\(messageIdHex)"
    }

    private func settleInitialTimelinePosition(viewModel: ConversationViewModel) {
        guard !isInitialTimelinePositionSettled else { return }
        isInitialTimelinePositionSettled = true
        pendingInitialPositionTarget = nil
        viewModel.suppressesInitialUnreadDivider = TimelineUnreadDivider.shouldSuppressForVisibleFirstUnread(
            firstUnreadRowKey: initialUnreadRowKey(viewModel: viewModel),
            visibleRowKeys: timelineVisibility.visibleRowKeys,
            didScrollToUnreadTarget: viewModel.conversationWindow?.anchor.kind == .firstUnread
        )
        if let unreadId = viewModel.initialWindowUnreadMessageId {
            firstUnreadOrderKey = viewModel.historyOrderKey(for: unreadId)
        }
        noteFirstUnreadPlacement(downArrowStops(viewModel: viewModel).firstUnread)
        markCurrentlyVisibleMessagesRead(viewModel: viewModel)
        prefetchNearbyMedia(viewModel: viewModel)
        reconcileTimelineTailVisibility(viewModel: viewModel)
    }

    private func isMeasuredConversationTail(_ viewModel: ConversationViewModel) -> Bool {
        measuredTimelineTail.isConversationTail(
            currentLastRowID: viewModel.timeline.last?.id,
            hasMoreAfter: viewModel.hasMoreAfter,
            isPaging: viewModel.isAwaitingPageCompletion || viewModel.isLoadingNewer || viewModel.isLoadingOlder
        )
    }

    private func reconcileTimelineTailVisibility(viewModel: ConversationViewModel) {
        guard isMeasuredConversationTail(viewModel), TimelineTailVisibility.isTailOnScreen(
            visibleTargetIDs: timelineTargetVisibility.visibleTargetIDs,
            bottomSentinelID: Self.timelineBottomID,
            hasMoreAfter: viewModel.hasMoreAfter
        ) else { return }
        if !isAtTimelineBottom {
            isAtTimelineBottom = true
        }
        if userMovedAwayFromTimelineBottom {
            userMovedAwayFromTimelineBottom = false
        }
        guard isInitialTimelinePositionSettled else { return }
        viewModel.markConversationReadThroughTail()
    }

    private func initialUnreadRowKey(viewModel: ConversationViewModel) -> String? {
        guard let initialUnreadMessageIdHex = viewModel.initialWindowUnreadMessageId else { return nil }
        return viewModel.timeline.first { item in
            guard case .message(let record, _) = item.kind else { return false }
            return record.messageIdHex == initialUnreadMessageIdHex
        }?.rowFrameKey
    }

    private func markCurrentlyVisibleMessagesRead(viewModel: ConversationViewModel) {
        guard isInitialTimelinePositionSettled else { return }
        let visibleRowKeys = timelineVisibility.visibleRowKeys
        guard !visibleRowKeys.isEmpty else { return }
        viewModel.timelineStore.recordVisibleRows(visibleRowKeys)
        viewModel.markVisibleMessagesRead(
            viewModel.records(forRowFrameKeys: visibleRowKeys)
        )
    }

    /// Tells the pinned date which day the topmost visible row belongs to.
    private func noteTopVisibleRowDay(viewModel: ConversationViewModel) {
        guard let top = viewModel.timelineStore.topmostVisibleRow(forRowFrameKeys: timelineVisibility.visibleRowKeys) else {
            if timelineDateViewport.headerID != nil { timelineDateViewport.headerID = nil }
            return
        }
        let headerID = viewModel.timelineDayHeadings(locale: locale).headerIDByItemID[top.id]
        if timelineDateViewport.headerID != headerID { timelineDateViewport.headerID = headerID }
    }

    private func prefetchNearbyMedia(viewModel: ConversationViewModel) {
        guard isInitialTimelinePositionSettled else { return }
        viewModel.prefetchMedia(nearVisibleRowKeys: timelineVisibility.visibleRowKeys)
    }

    private func scrollTo(_ itemId: String, proxy: ScrollViewProxy, anchor: UnitPoint) {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            proxy.scrollTo(itemId, anchor: anchor)
        }
    }

    /// Queues a reaction tapped while the app is still reconnecting. Returns false when it can be sent now.
    private func queueReactionIfNotReady(_ emoji: String, on record: AppMessageRecordFfi, status: MessageStatus, viewModel: ConversationViewModel) -> Bool {
        guard !viewModel.canSendMessages else {
            // The latest tap wins over a reaction still waiting for readiness.
            pendingMessageActions.supersedeReaction(emoji, messageIdHex: record.messageIdHex)
            return false
        }
        let mine = viewModel.reactions(for: record.messageIdHex).contains { $0.emoji == emoji && $0.mine }
        pendingMessageActions.enqueue(
            .react(emoji: emoji, adds: !mine), messageIdHex: record.messageIdHex,
            accountRef: appState.activeAccountRef, payload: ActionsTarget(record: record, status: status)
        )
        return true
    }

    private func resumePendingMessageActions() {
        guard let viewModel else { return }
        pendingMessageActions.resume(pendingActionsEnvironment(viewModel: viewModel))
    }

    private func pendingActionsEnvironment(viewModel: ConversationViewModel) -> PendingMessageActionsModel<ActionsTarget>.Environment {
        PendingMessageActionsModel<ActionsTarget>.Environment(
            activeAccountRef: { appState.activeAccountRef },
            canSend: {
                MessageActionsReconnect.canRunQueuedReaction(
                    canSendMessages: viewModel.canSendMessages,
                    isReactionDetailsOpen: reactionDetailsTarget != nil
                )
            },
            // Never present the block confirmation on top of another menu or sheet.
            canPresentBlock: {
                blockedUsers.canMutate && actionsTarget == nil && emojiPickerTarget == nil
                    && reactionDetailsTarget == nil && blockTarget == nil
            },
            isStillValid: { !viewModel.isDeleted($0.payload.record.messageIdHex) },
            isReactionMine: { target, emoji in
                viewModel.reactions(for: target.record.messageIdHex).contains { $0.emoji == emoji && $0.mine }
            },
            sendReaction: { target, emoji in
                await handlePickedReaction(emoji, on: target.record, viewModel: viewModel) { details in
                    if let details { reactionDetailsTarget = details }
                }
            },
            presentBlock: { target in
                if canBlockAuthor(of: target.record, viewModel: viewModel) { blockTarget = target }
            },
            reportTimeout: { kind in
                let title: String
                switch kind {
                case .react: title = L10n.string("Reaction failed")
                case .block: title = L10n.string("Couldn't block user")
                }
                appState.present(.error(title, message: L10n.string("Please try again.")))
            }
        )
    }

    private func canReply(to record: AppMessageRecordFfi, viewModel: ConversationViewModel) -> Bool {
        viewModel.offersSendActions
            && !record.messageIdHex.isEmpty
            && !viewModel.isDeleted(record.messageIdHex)
    }

    private func beginReply(to record: AppMessageRecordFfi, viewModel: ConversationViewModel) {
        guard !popTransition.isNavigating else { return }
        guard canReply(to: record, viewModel: viewModel) else { return }
        cancelEdit()
        viewModel.replyingTo = record
        requestComposerFocus()
    }

    private func beginEdit(_ message: AppMessageRecordFfi, viewModel: ConversationViewModel) {
        guard MessageEditingPolicy.canEdit(
            message,
            isDeleted: viewModel.isDeleted(message.messageIdHex),
            canSendMessages: viewModel.offersSendActions,
            myAccountId: viewModel.myAccountId
        ) else { return }
        let preservedDraft = composer.editSession?.preservedDraft ?? composer.draft
        let preservedMediaDrafts = composer.editSession?.preservedMediaDrafts ?? composer.mediaDrafts
        let preservedMentionState = composer.editSession?.preservedMentionState
            ?? viewModel.composerMentionDraftState(for: preservedDraft)
        let preservedReplyTargetMessageIdHex = composer.editSession?.preservedReplyTargetMessageIdHex
            ?? viewModel.replyTargetMessageIdHex
        viewModel.replyingTo = nil
        composer.mediaDrafts.removeAll()
        cancelVoiceRecording()
        // Dictation belongs to the draft it started on; it must not land in,
        // or be sent from, another one.
        composer.dictation.cancel()
        composer.editSession = ConversationComposerState.EditSession(
            message: message,
            preservedDraft: preservedDraft,
            preservedMediaDrafts: preservedMediaDrafts,
            preservedMentionState: preservedMentionState,
            preservedReplyTargetMessageIdHex: preservedReplyTargetMessageIdHex
        )
        composer.draft = viewModel.editingText(for: message)
        requestComposerFocus()
    }

    private func refreshComposerTextOverage() {
        let draft = composer.draft
        let utf8Count = draft.utf8.count
        if utf8Count <= ContentSanitizer.maxMessageLength {
            var atCount = 0
            for byte in draft.utf8 where byte == 0x40 {
                atCount += 1
            }
            // Each @ may gain a 63-character npub when mentions are expanded.
            if atCount <= (ContentSanitizer.maxMessageLength - utf8Count) / 63 {
                if composer.textOverage != nil {
                    composer.textOverage = nil
                }
                return
            }
        }
        let nextOverage = OutgoingSendSizePolicy.textOverage(viewModel?.preparedComposerText(draft))
        if composer.textOverage != nextOverage {
            composer.textOverage = nextOverage
        }
    }

    private var editSubmissionEnabled: Bool {
        guard let editSession = composer.editSession, let viewModel,
              let outgoing = viewModel.preparedComposerText(composer.draft)
        else { return composer.editSession == nil }
        return outgoing != editSession.message.plaintext
    }

    private var batchDeleteInFlight: Bool {
        batchDeleteOperationID != nil
    }

    private func cancelEdit() {
        guard let editSession = composer.editSession else { return }
        composer.dictation.cancel()
        composer.editSession = nil
        viewModel?.restoreComposerMentionDraftState(editSession.preservedMentionState)
        viewModel?.restoreReplyTarget(messageIdHex: editSession.preservedReplyTargetMessageIdHex)
        composer.draft = editSession.preservedDraft
        refreshComposerTextOverage()
        composer.mediaDrafts = editSession.preservedMediaDrafts
    }

    private func acceptInvite(viewModel: ConversationViewModel) {
        Task {
            guard let updated = await viewModel.acceptInvite() else { return }
            if MediaAutoDownloadStore.shared.needsContactsSync {
                AttachmentPolicyBridge.shared.policyDidChange()
            }
            onGroupChanged?(updated)
        }
    }

    private func prepareInviteDecline(viewModel: ConversationViewModel) {
        inviteDeclineTask = Task {
            switch await viewModel.prepareInviteDecline() {
            // Awaited in this task, so Accept can't start between the read and the decline.
            case .decline: await finishInviteDecline(viewModel: viewModel, steppingDown: false)
            case .stepDownFirst: showStepDownDeclineConfirmation = true
            case .blocked(let reason):
                Haptics.error()
                appState.present(.error(L10n.string("Couldn't decline invitation"), message: reason))
            case nil: break
            }
        }
    }

    private func finishInviteDecline(viewModel: ConversationViewModel, steppingDown: Bool) async {
        guard let updated = await viewModel.declineInvite(steppingDown: steppingDown) else { return }
        onGroupChanged?(updated)
        onGroupLeft?(updated.groupIdHex)
    }

    private func send() {
        guard viewModel?.canSendMessages == true else { return }
        guard composer.editSession != nil || composerHasSavedDraft else { return }
        // Attachments still preparing would be missing from the snapshot.
        guard composer.editSession != nil || composer.preparingAttachmentCount == 0 else { return }
        // Reject over-limit text before any snapshot, staging, edit or send so
        // the draft, reply target and attachments stay exactly as they are.
        if let viewModel,
           let rejection = ConversationSendPreparation.textRejection(
               forOutgoing: viewModel.preparedComposerText(composer.draft)
           ) {
            presentComposerSizeRejection(rejection)
            return
        }
        if let editSession = composer.editSession, editSubmissionEnabled, let viewModel {
            let editedContent = composer.draft
            // The save restores the preserved draft when it lands; dictation
            // finishing meanwhile would be lost or mixed into it.
            composer.dictation.cancel()
            composer.editSaveInFlight = true
            Task {
                defer { composer.editSaveInFlight = false }
                guard await viewModel.editMessage(editSession.message, content: editedContent) else { return }
                guard composer.editSession?.id == editSession.id else { return }
                composer.editSession = nil
                viewModel.restoreComposerMentionDraftState(editSession.preservedMentionState)
                viewModel.restoreReplyTarget(messageIdHex: editSession.preservedReplyTargetMessageIdHex)
                composer.draft = editSession.preservedDraft
                refreshComposerTextOverage()
                composer.mediaDrafts = editSession.preservedMediaDrafts
            }
            return
        }
        guard let viewModel, let accountRef = draftAccountRef, viewModel.canSendMessages else { return }
        if appState.conversationDraftStore.conflictedKeys.contains(
            ConversationDraftKey(accountRef: accountRef, groupIdHex: chat.groupIdHex)
        ) {
            composer.showDraftConflictAlert = true
            return
        }
        if let rejection = ConversationSendPreparation.removeOversizedAttachments(from: &composer.mediaDrafts) {
            persistCurrentDraft()
            presentComposerSizeRejection(rejection)
            return
        }
        let originalAttachments = composer.mediaDrafts
        let originalReply = viewModel.replyTargetMessageIdHex
        let mentionState = viewModel.composerMentionDraftState(for: composer.draft)
        let saved = ConversationDraftSnapshot(canonicalText: mentionState.canonicalText.trimmingCharacters(in: .whitespacesAndNewlines),
            replyToMessageIdHex: originalReply, mediaAttachments: originalAttachments)
        guard !saved.canonicalText.isEmpty || !originalAttachments.isEmpty else { return }
        if let outgoing = viewModel.preparedComposerText(composer.draft) {
            let customEmoji = viewModel.customEmojiUsed(in: outgoing)
            if !customEmoji.isEmpty {
                let submitted = ConversationDraftSnapshot(canonicalText: mentionState.canonicalText,
                                                          replyToMessageIdHex: originalReply, mediaAttachments: [])
                sendWithCustomEmoji(outgoing, emoji: customEmoji, replyTargetId: originalReply,
                                    submitted: submitted, viewModel: viewModel)
                return
            }
        }

        // Everything up to the staged bubble is synchronous: the draft round-trip
        // and MDK are not on the path to the user's first visual acknowledgment.
        // The store is told first so clearing the composer below can't delete the
        // draft the queued submission still has to claim by revision.
        let tapped = appState.productAnalytics.beginTiming()
        let composerState = (draft: composer.draft, mediaDrafts: composer.mediaDrafts)
        let tappedContents = ConversationComposerContents(
            draft: composer.draft,
            mediaDrafts: composer.mediaDrafts,
            replyTargetMessageIdHex: originalReply
        )
        guard let payload = ConversationSendPreparation.prepare(draft: &composer.draft, mediaDrafts: &composer.mediaDrafts, viewModel: viewModel),
              let staged = viewModel.stagePreparedSend(
                  text: payload.text,
                  attachments: payload.attachments,
                  replyTargetMessageIdHex: originalReply
              ) else {
            // Nothing left the composer: put it back exactly as it was. This is
            // still the tap's own runloop turn, so no newer edit can be lost.
            viewModel.restoreComposerMentionDraftState(mentionState)
            composer.draft = composerState.draft
            refreshComposerTextOverage()
            composer.mediaDrafts = composerState.mediaDrafts
            return
        }
        // Until MDK holds a large attachment as a file in the draft, there is
        // no draft revision to claim: clearing the composer deletes the saved
        // draft, and a failed send stays in its bubble.
        let sendsThroughDraft = appState.conversationDraftStore.sendsThroughDraft(
            payload.attachments, accountRef: accountRef, groupIdHex: chat.groupIdHex
        )
        if sendsThroughDraft {
            appState.conversationDraftStore.beginQueuedSend(accountRef: accountRef, groupIdHex: chat.groupIdHex)
        }
        // The bubble is already in the timeline above. Everything below is
        // viewport follow-up: it never gates the local row, and when the window
        // is already on the live tail it issues no window command at all — a
        // redundant `returnToLatest` here delays MDK's pending-row projection.
        isAtTimelineBottom = true
        userMovedAwayFromTimelineBottom = false
        viewModel.followConversationLatest()
        composerSendBottomScrollRequest &+= 1

        guard sendsThroughDraft else {
            viewModel.enqueueStagedSubmission {
                if let rejection = await viewModel.submitStagedSend(staged) {
                    recoverSizeRejectedSend(staged, rejection: rejection, tapped: tappedContents, mentionState: mentionState)
                }
            }
            return
        }

        // `ConversationDraftStore` admits one revision-checked submission at a
        // time, so queued sends serialize here while their bubbles are already up.
        viewModel.enqueueStagedSubmission {
            let store = appState.conversationDraftStore
            do {
                let revision = try await store.prepareSend(saved, accountRef: accountRef, groupIdHex: chat.groupIdHex)
                appState.productAnalytics.recordTiming(.sendDraftReady, since: tapped)
                let rejection = await viewModel.submitStagedSend(staged, draftRevision: revision) { accepted in
                    await store.finishSend(accountRef: accountRef, groupIdHex: chat.groupIdHex, accepted: accepted)
                }
                if let rejection {
                    recoverSizeRejectedSend(staged, rejection: rejection, tapped: tappedContents, mentionState: mentionState)
                }
            } catch {
                // The draft never reached a revision, so the submission was
                // never admitted. Leave the message in its bubble as a failed
                // send rather than publishing outside the revision-checked flow
                // or clobbering whatever the composer holds by now.
                appState.productAnalytics.recordTiming(.sendDraftReady, since: tapped, outcome: .failure)
                viewModel.failStagedSend(staged)
                if let rejection = ConversationSendPreparation.draftRejection(for: error, attachments: staged.attachments) {
                    recoverSizeRejectedSend(staged, rejection: rejection, tapped: tappedContents, mentionState: mentionState)
                } else {
                    appState.present(UserFacingError.toast(title: L10n.string("Send failed"), error: error))
                }
            }
            // A newer draft typed while this send was queued may have been
            // overwritten by its submitted snapshot; re-persist what's in the
            // composer now.
            if composer.editSession == nil, !composer.draft.isEmpty || !composer.mediaDrafts.isEmpty {
                persistCurrentDraft()
            }
        }
    }

    /// Custom emoji messages publish through `sendTaggedMedia`, which has no
    /// draft revision or client token. The chat is claimed in the draft store
    /// for the whole send, so this and any reopened composer keep Send
    /// disabled and refuse attachments while the draft stays visible. Once MDK
    /// accepts it, the store clears the saved draft (even if this view is
    /// gone) and the composer on screen clears itself in
    /// `reconcileAcceptedCustomEmojiSend`. Any failure keeps the draft with an
    /// inline error so Send retries without re-uploading.
    private func sendWithCustomEmoji(
        _ text: String,
        emoji: [CustomEmojiSendable],
        replyTargetId: String?,
        submitted: ConversationDraftSnapshot,
        viewModel: ConversationViewModel
    ) {
        guard !viewModel.isSendingCustomEmojiMessage else { return }
        // A composer still showing an already accepted message clears instead.
        reconcileAcceptedCustomEmojiSend()
        guard !composer.draft.isEmpty else { return }
        guard composer.mediaDrafts.isEmpty else {
            viewModel.reportCustomEmojiSendError(.mixedWithAttachments)
            return
        }
        Task {
            await viewModel.sendCustomEmojiMessage(text: text, replyTargetId: replyTargetId, emoji: emoji, draft: submitted)
        }
    }

    /// Clears the composer on screen after its chat's custom emoji send was
    /// accepted, but only while it still shows exactly what was submitted:
    /// any change to the text, reply target, edit session or attachments
    /// during the upload keeps the composer.
    private func reconcileAcceptedCustomEmojiSend() {
        guard let viewModel, let accepted = viewModel.acceptedCustomEmojiSend,
              CustomEmojiComposerReconciliation.clears(
                  submitted: accepted.submitted,
                  canonicalText: viewModel.composerMentionDraftState(for: composer.draft).canonicalText,
                  replyTargetId: viewModel.replyTargetMessageIdHex,
                  hasMediaDrafts: !composer.mediaDrafts.isEmpty,
                  isEditing: composer.editSession != nil
              ) else { return }
        _ = viewModel.consumeComposerText(composer.draft)
        if viewModel.replyTargetMessageIdHex != nil {
            viewModel.restoreReplyTarget(messageIdHex: nil)
        }
        composer.draft = ""
        viewModel.consumeAcceptedCustomEmojiSend(accepted.id)
        isAtTimelineBottom = true
        userMovedAwayFromTimelineBottom = false
        viewModel.followConversationLatest()
        composerSendBottomScrollRequest &+= 1
    }

    private func openComposerCustomEmojiPicker() {
        guard composer.editSession == nil, let viewModel, viewModel.canSendCustomEmoji else { return }
        let emoji = viewModel.customEmojiSendables
        guard !emoji.isEmpty else { return }
        composer.customEmojiPicker = ConversationComposerState.CustomEmojiPicker(emoji: emoji)
    }

    /// Reports a size rejection whose message is still in the composer.
    private func presentComposerSizeRejection(_ rejection: OutgoingSendSizeRejection) {
        Haptics.error()
        let notice = ConversationSendRecovery.notice(for: rejection, restored: true)
        appState.present(.error(notice.title, message: notice.message))
    }

    private func recoverSizeRejectedSend(
        _ staged: StagedOutgoingSend,
        rejection: OutgoingSendSizeRejection,
        tapped: ConversationComposerContents,
        mentionState: ComposerMentionDraftState
    ) {
        guard let viewModel else { return }
        let restored = ConversationSendRecovery.restoredContents(
            after: rejection,
            tapped: tapped,
            current: ConversationComposerContents(
                draft: composer.draft,
                mediaDrafts: composer.mediaDrafts,
                replyTargetMessageIdHex: viewModel.replyTargetMessageIdHex
            ),
            isEditing: composer.editSession != nil
        )
        if let restored {
            viewModel.restoreComposerMentionDraftState(mentionState)
            viewModel.restoreReplyTarget(messageIdHex: restored.replyTargetMessageIdHex)
            composer.mediaDrafts = restored.mediaDrafts
            composer.draft = restored.draft
            refreshComposerTextOverage()
        }
        viewModel.settleSizeRejectedSend(staged, rejection: rejection, restoredToComposer: restored != nil)
    }

    private func admitSendOrWarn() -> Bool {
        if viewModel?.canSendMessages == true { return true }
        if let message = viewModel?.sendBlockedMessage { appState.present(.warning(message)) }
        return false
    }

    private func handleComposerAvailabilityChange(composerHidden: Bool) {
        guard composerHidden else { return }
        cancelEdit()
        composer.dictation.cancel()
        if let recording = composer.voiceRecorder.finishIfActive() {
            addVoiceRecording(recording)
        }
        composer.showCameraCapture = false
        composer.showPhotoLibraryPicker = false
        composer.mediaSelection = nil
        composer.showFileImporter = false
        composer.showLocationPicker = false
        composer.pollComposerSession = nil
        composer.showContactPicker = false
        composer.showUserPicker = false
        composer.showGiphySearch = false
        dismissKeyboard()
    }

    private var isRuntimeReadyForDraftLoad: Bool {
        appState.canUseRuntimeForLocalForegroundWork && !appState.isRuntimeWarmingUp
    }

    @discardableResult
    private func restorePersistedDraft(surfacesTransientFailures: Bool = true) async -> ConversationDraftLoadResult? {
        guard let draftAccountRef, let viewModel else { return nil }
        let draftBeforeLoad = composer.draft
        let mediaIDsBeforeLoad = composer.mediaDrafts.map(\.id)
        let replyBeforeLoad = viewModel.replyTargetMessageIdHex
        let result = await appState.conversationDraftStore.loadSnapshot(
            accountRef: draftAccountRef,
            groupIdHex: chat.groupIdHex,
            surfacesTransientFailures: surfacesTransientFailures
        )
        // Transient and cancelled results are retried by the caller, and writes
        // keep the draft's files meanwhile. After a failed read nothing could
        // show or remove them, so writes stop keeping them.
        guard result.hydratesComposer, !Task.isCancelled, composer.editSession == nil else {
            if result == .failed { composer.draftHydrationFailed = true }
            return result
        }
        composer.didRestorePersistedDraft = true
        composer.draftHydrationFailed = false
        guard case .loaded(let loaded) = result, let snapshot = loaded else {
            guard composer.draft == draftBeforeLoad,
                  composer.mediaDrafts.map(\.id) == mediaIDsBeforeLoad,
                  viewModel.replyTargetMessageIdHex == replyBeforeLoad
            else { return result }
            composer.draft = ""
            composer.mediaDrafts.removeAll()
            viewModel.restoreReplyTarget(messageIdHex: nil)
            return result
        }
        guard !Task.isCancelled else { return result }
        guard composer.draft == draftBeforeLoad,
              composer.mediaDrafts.map(\.id) == mediaIDsBeforeLoad,
              viewModel.replyTargetMessageIdHex == replyBeforeLoad
        else {
            // Edited while loading: the edit wins, but the saved attachments
            // stay. Leaving one out would have MDK delete its file.
            // Attachments removed during the read stay removed.
            let removed = Set(mediaIDsBeforeLoad).subtracting(composer.mediaDrafts.map(\.id))
            let merged = ConversationDraftHydrationGate.attachments(
                composer: composer.mediaDrafts, loaded: snapshot.mediaAttachments.filter { !removed.contains($0.id) })
            if merged.map(\.id) != composer.mediaDrafts.map(\.id) {
                composer.mediaDrafts = merged
                persistCurrentDraft()
            }
            return result
        }
        let mentionState = ComposerMentionDraftState(
            canonicalText: snapshot.canonicalText,
            mentionDisplayName: { appState.mentionDisplayName(for: $0) }
        )
        viewModel.restoreComposerMentionDraftState(mentionState)
        viewModel.restoreReplyTarget(messageIdHex: snapshot.replyToMessageIdHex)
        composer.mediaDrafts = snapshot.mediaAttachments
        composer.draft = mentionState.draft
        refreshComposerTextOverage()
        return result
    }

    private func resolveDraftConflict(keepLocal: Bool) {
        guard let accountRef = draftAccountRef else { return }
        let targetGroupIdHex = chat.groupIdHex
        Task {
            do {
                try await appState.conversationDraftStore.resolveConflict(
                    accountRef: accountRef,
                    groupIdHex: targetGroupIdHex,
                    keepLocal: keepLocal
                )
                guard draftAccountRef == accountRef, chat.groupIdHex == targetGroupIdHex else { return }
                if !keepLocal {
                    await restorePersistedDraft()
                } else if composer.editSession == nil,
                          !composer.draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !composer.mediaDrafts.isEmpty
                            || viewModel?.replyTargetMessageIdHex != nil {
                    persistCurrentDraft()
                }
            } catch {
                guard draftAccountRef == accountRef, chat.groupIdHex == targetGroupIdHex else { return }
                appState.present(UserFacingError.toast(title: L10n.string("Draft changed"), error: error))
            }
        }
    }

    private func reconcileDraftMediaUploads() {
        viewModel?.reconcileDraftMediaUploads(composer.mediaDrafts + (composer.editSession?.preservedMediaDrafts ?? []))
    }

    private func persistComposerChange(text: String? = nil) {
        guard ConversationDraftHydrationGate.countsAsComposerChange(
            isHydrated: composer.didRestorePersistedDraft,
            alreadyChanged: composer.composerChangedBeforeDraftRestore,
            composerIsEmpty: (text ?? composer.draft).isEmpty && composer.mediaDrafts.isEmpty
                && viewModel?.replyTargetMessageIdHex == nil
        ) else { return }
        if !composer.didRestorePersistedDraft { composer.composerChangedBeforeDraftRestore = true }
        persistCurrentDraft(text: text)
    }

    private func persistCurrentDraft(text: String? = nil) {
        let text = text ?? composer.draft
        let mentionState = viewModel?.composerMentionDraftState(for: text)
            ?? ComposerMentionDraftState(draft: text, selectedMentions: [])
        persistDraft(
            mentionState,
            mediaAttachments: composer.mediaDrafts,
            replyToMessageIdHex: viewModel?.replyTargetMessageIdHex
        )
    }

    private func persistDraft(
        _ mentionState: ComposerMentionDraftState,
        mediaAttachments: [MediaDraftAttachment],
        replyToMessageIdHex: String?
    ) {
        guard viewModel?.isLocallyReset != true, let draftAccountRef else { return }
        // An untouched composer that never hydrated (runtime still resuming)
        // must not overwrite or delete the saved draft.
        guard composer.didRestorePersistedDraft || composer.composerChangedBeforeDraftRestore else { return }
        appState.conversationDraftStore.setDraft(
            ConversationDraftSnapshot(
                canonicalText: mentionState.canonicalText,
                replyToMessageIdHex: replyToMessageIdHex,
                mediaAttachments: mediaAttachments
            ),
            accountRef: draftAccountRef,
            groupIdHex: chat.groupIdHex,
            keepsSavedFiles: keepsSavedDraftFiles
        )
    }

    /// Whether the composer has the saved draft (or it couldn't be read). Until
    /// then it may be typed in, but sends nothing and takes no attachments: a
    /// send would claim or clear a draft whose files it doesn't show, and an
    /// attachment added now would have to be merged with the saved ones.
    private var composerHasSavedDraft: Bool { !keepsSavedDraftFiles }

    /// Until the composer has the saved draft, a write it makes keeps the
    /// draft's files: leaving one out would have MDK delete it.
    private var keepsSavedDraftFiles: Bool {
        ConversationDraftHydrationGate.keepsSavedFiles(
            isHydrated: composer.didRestorePersistedDraft,
            hydrationFailed: composer.draftHydrationFailed
        )
    }

    private func takePhoto() {
        guard composer.editSession == nil else { return }
        guard canBeginMediaSelection() else { return }
        guard UIImagePickerController.isSourceTypeAvailable(.camera) else {
            appState.present(.warning(L10n.string("Camera is not available on this device")))
            return
        }
        composer.showCameraCapture = true
    }

    private func openPhotoLibrary() {
        guard composer.editSession == nil else { return }
        guard canBeginMediaSelection() else { return }
        composer.showPhotoLibraryPicker = true
    }

    private func receiveDroppedFiles(_ urls: [URL]) -> Bool {
        let fileURLs = ChatSplitSelection.droppedFileURLs(urls)
        guard !fileURLs.isEmpty, composer.editSession == nil, canBeginMediaSelection() else { return false }
        addFileAttachments(fileURLs)
        return true
    }

    private func openFileImporter() {
        guard composer.editSession == nil else { return }
        guard canBeginMediaSelection() else { return }
        composer.fileProductTicket = appState.productAnalytics.ticket()
        composer.showFileImporter = true
    }

    private func openLocationPicker() {
        guard composer.editSession == nil else { return }
        guard admitSendOrWarn() else { return }
        composer.showLocationPicker = true
    }

    private func openPollComposer() {
        guard composer.editSession == nil,
              let viewModel,
              viewModel.canCreatePolls,
              let accountRef = appState.activeAccountRef
        else { return }
        composer.pollComposerSession = PollComposerSession(accountRef: accountRef)
    }

    private func openContactPicker() {
        guard composer.editSession == nil else { return }
        guard canBeginMediaSelection() else { return }
        composer.showContactPicker = true
    }

    private func openUserPicker() {
        guard composer.editSession == nil else { return }
        guard admitSendOrWarn() else { return }
        composer.showUserPicker = true
    }

    private func openGiphySearch() {
        guard composer.editSession == nil else { return }
        guard admitSendOrWarn() else { return }
        guard GiphyBuildConfig.current().isAvailable else {
            appState.present(.warning(L10n.string("GIF search isn't configured in this build.")))
            return
        }
        composer.showGiphySearch = true
    }

    private func sendGiphyResult(_ result: GiphySearchResult) {
        guard admitSendOrWarn(), let viewModel else { return }
        Task { await viewModel.sendPreparedComposerText(result.media.wireText) }
    }

    private func pasteImage(_ image: UIImage) {
        guard composer.editSession == nil else { return }
        guard canBeginMediaSelection() else { return }
        addCameraImage(image)
    }

    private func pasteFiles(_ items: [ComposerPastedFileItem]) {
        guard !items.isEmpty, composer.editSession == nil else { return }
        guard canBeginMediaSelection() else { return }
        let maxSlots = remainingMediaDraftSlots
        let taskID = UUID()
        let finishPreparing = composer.beginAttachmentPreparation()
        let task = Task { @MainActor in
            defer {
                finishPreparing()
                composer.pasteFileTasks.removeValue(forKey: taskID)
            }
            let staging = await ComposerPasteFileImporter.stageFiles(items, maxFiles: maxSlots)
            defer {
                if let stagingDirectory = staging.stagingDirectory {
                    ComposerPasteFileImporter.removeStagingDirectory(stagingDirectory)
                }
            }
            guard !Task.isCancelled, composerTakesIncomingFiles else { return }
            if let firstFailure = staging.firstFailure {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: firstFailure))
            }
            if staging.hadOverflow, remainingMediaDraftSlots >= staging.stagedURLs.count {
                presentMaxAttachmentWarning()
            }
            guard !staging.stagedURLs.isEmpty else { return }
            var addedCount = 0
            let adding = addFileAttachments(
                staging.stagedURLs,
                onlyWhileTakingIncomingFiles: true,
                onCommitted: { addedCount += 1 }
            )
            if let adding {
                _ = await withTaskCancellationHandler {
                    await adding.value
                } onCancel: {
                    adding.cancel()
                }
            }
            guard !Task.isCancelled else { return }
            if addedCount > 0 {
                UIAccessibility.post(
                    notification: .announcement,
                    argument: L10n.plural("%lld attachments added", Int64(addedCount))
                )
            }
        }
        composer.pasteFileTasks[taskID] = task
    }

    private func sendSharedLocation(latitude: Double, longitude: Double) {
        guard let viewModel, viewModel.canSendMessages else { return }
        let text = SharedLocationText.value(latitude: latitude, longitude: longitude)
        Task { await viewModel.sendPreparedComposerText(text) }
    }

    private func sendSharedUser(name: String?, npub: String) {
        guard let viewModel, viewModel.canSendMessages,
              let text = SharedUserText.value(name: name, npub: npub) else { return }
        Task { await viewModel.sendPreparedComposerText(text) }
    }

    private func addContactCard(_ contact: CNContact) {
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            do {
                let data = try ContactCardExport.data(for: contact)
                let attachment = try await MediaDraftProcessor.preparedAttachment(
                    from: data,
                    fileName: ContactCardExport.fileName(for: contact),
                    typeIdentifier: "public.vcard"
                )
                try appendMediaDraft(attachment)
            } catch is CancellationError {
                return
            } catch {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add contact"), error: error))
            }
        }
    }

    private func addCameraImage(_ image: UIImage) {
        let timing = appState.productAnalytics.beginTiming()
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            var outcome = HostPerformanceOutcomeFfi.failure
            defer { appState.productAnalytics.recordTiming(.cameraPrepare, since: timing, outcome: outcome) }
            do {
                let attachment = try await MediaDraftProcessor.preparedAttachment(from: image, fileName: nil)
                if try appendMediaDraft(attachment) { outcome = .success }
            } catch is CancellationError {
                return
            } catch {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
            }
        }
    }

    private func addCameraCapture(_ capture: CameraCapture) {
        let timing = appState.productAnalytics.beginTiming()
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            var outcome = HostPerformanceOutcomeFfi.failure
            defer { appState.productAnalytics.recordTiming(.cameraPrepare, since: timing, outcome: outcome) }
            do {
                let attachment: MediaDraftAttachment
                switch capture.content {
                case .photo(let data):
                    attachment = try await MediaDraftProcessor.preparedAttachment(
                        from: data,
                        fileName: "camera.jpg",
                        typeIdentifier: UTType.jpeg.identifier
                    )
                case .video(let url):
                    defer { try? FileManager.default.removeItem(at: url) }
                    attachment = try await MediaDraftProcessor.preparedAttachment(fromFileURL: url)
                }
                if try appendMediaDraft(attachment) { outcome = .success }
            } catch is CancellationError {
                return
            } catch {
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
            }
        }
    }

    private func addPhotoLibrarySelections(_ selections: [PhotoLibrarySelection]) {
        guard let viewModel, viewModel.canAddMediaAttachments else {
            appState.present(.warning(L10n.string("Media is not available in this group")))
            return
        }
        guard remainingMediaDraftSlots > 0 else {
            presentMaxAttachmentWarning()
            return
        }

        let selected = Array(selections.prefix(remainingMediaDraftSlots))
        guard !selected.isEmpty else { return }
        if selected.count < selections.count {
            presentMaxAttachmentWarning()
        }

        let timing = appState.productAnalytics.beginTiming()
        let finishPreparing = composer.beginAttachmentPreparation()
        Task { @MainActor in
            defer { finishPreparing() }
            var outcome = HostPerformanceOutcomeFfi.failure
            defer { appState.productAnalytics.recordTiming(.libraryPrepare, since: timing, outcome: outcome) }
            var prepared: [MediaDraftAttachment] = []
            for selection in selected {
                do {
                    let attachment = try await MediaDraftProcessor.preparedAttachment(
                        from: selection.data,
                        fileName: selection.fileName,
                        typeIdentifier: selection.typeIdentifier
                    )
                    prepared.append(attachment)
                } catch is CancellationError {
                    return
                } catch {
                    appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
                }
            }
            guard !prepared.isEmpty else { return }
            if appendPreparedVisualDrafts(prepared), prepared.count == selected.count { outcome = .success }
        }
    }

    private func appendPreparedVisualDrafts(_ attachments: [MediaDraftAttachment]) -> Bool {
        guard admitsPreparedAttachments() else { return false }
        let availableSlots = max(0, MediaDraftProcessor.maxAttachmentCount - composer.mediaDrafts.count)
        let slotted = Array(attachments.prefix(availableSlots))
        guard !slotted.isEmpty else {
            presentMaxAttachmentWarning()
            return false
        }
        let (accepted, refused) = MediaFileUploadLimit.admitting(slotted, alongside: composer.mediaDrafts)
        composer.mediaDrafts.append(contentsOf: accepted)
        if slotted.count < attachments.count {
            presentMaxAttachmentWarning()
        }
        if refused > 0 {
            presentBatchLimitWarning()
        }
        requestComposerFocus()
        return accepted.count == attachments.count
    }

    private func addFileImporterResult(_ result: Result<[URL], Error>) {
        let outcome: ProductOutcome
        switch result {
        case .success(let urls): outcome = urls.isEmpty ? .cancelled : .success
        case .failure(let error): outcome = (error as NSError).code == NSUserCancelledError ? .cancelled : .failure
        }
        appState.productAnalytics.record(.attachment(.picker, outcome), ticket: composer.fileProductTicket)
        composer.fileProductTicket = nil
        switch result {
        case .success(let urls):
            addFileAttachments(urls)
        case .failure(let error):
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
        }
    }

    @discardableResult
    private func addFileAttachments(
        _ urls: [URL],
        onlyWhileTakingIncomingFiles: Bool = false,
        onCommitted: (@MainActor () -> Void)? = nil
    ) -> Task<[URL], Never>? {
        guard let viewModel, viewModel.canAddMediaAttachments else {
            appState.present(.warning(L10n.string("Media is not available in this group")))
            return nil
        }
        guard remainingMediaDraftSlots > 0 else {
            presentMaxAttachmentWarning()
            return nil
        }
        let selected = Array(urls.prefix(remainingMediaDraftSlots))
        if selected.count < urls.count {
            presentMaxAttachmentWarning()
        }

        // Keep-first audio policy for every file source (drop, importer, incoming files):
        // a second audio file is skipped with the notice below, never replacing the first.
        let finishPreparing = composer.beginAttachmentPreparation()
        return Task { @MainActor in
            defer { finishPreparing() }
            var skippedAudio = false
            defer {
                if skippedAudio {
                    appState.present(.warning(L10n.string("A message can carry one audio file, so only the first was added")))
                }
            }
            for (index, url) in selected.enumerated() {
                if Task.isCancelled { return Array(selected[index...]) }
                let isSecurityScoped = url.startAccessingSecurityScopedResource()
                defer {
                    if isSecurityScoped {
                        url.stopAccessingSecurityScopedResource()
                    }
                }
                let source = try? url.resourceValues(forKeys: [.fileSizeKey, .contentTypeKey, .nameKey])
                let kind = MediaDraftProcessor.kind(
                    for: source?.contentType?.identifier,
                    fileName: source?.name ?? url.lastPathComponent
                )
                if kind == .audio, composer.mediaDrafts.contains(where: { $0.kind == .audio }) {
                    skippedAudio = true
                    continue
                }
                if let size = source?.fileSize,
                   MediaDraftProcessor.sendsSourceBytes(kind),
                   !MediaFileUploadLimit.fits(size, alongside: MediaDraftProcessor.draftsKept(
                       composer.mediaDrafts, addingAudio: kind == .audio
                   ).map(\.data.count)) {
                    presentBatchLimitWarning()
                    continue
                }
                do {
                    let attachment = try await MediaDraftProcessor.preparedAttachment(fromFileURL: url)
                    if Task.isCancelled { return Array(selected[index...]) }
                    if onlyWhileTakingIncomingFiles, !composerTakesIncomingFiles { return Array(selected[index...]) }
                    if attachment.kind == .audio, composer.mediaDrafts.contains(where: { $0.kind == .audio }) {
                        skippedAudio = true
                        continue
                    }
                    if try appendMediaDraft(attachment) {
                        onCommitted?()
                    }
                } catch is CancellationError {
                    return Array(selected[index...])
                } catch {
                    appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
                }
            }
            return []
        }
    }

    private var composerTakesIncomingFiles: Bool {
        viewModel != nil && isConversationOnScreen && composer.editSession == nil && composerHasSavedDraft
            && viewModel?.composerAdmitsNewAttachments != false
    }

    private var acceptsIncomingFiles: Bool {
        composerTakesIncomingFiles && incomingFileRoute.map(appState.navigation.hasIncomingFiles(for:)) == true
    }

    private var incomingFileRoute: VisibleChatRoute? {
        guard let draftAccountRef, draftAccountRef == appState.activeAccountRef else { return nil }
        return VisibleChatRoute(accountRef: draftAccountRef, groupIdHex: chat.groupIdHex)
    }

    private func attachIncomingFiles() {
        guard acceptsIncomingFiles, let route = incomingFileRoute else { return }
        let urls = appState.navigation.takeIncomingFiles(for: route)
        guard !urls.isEmpty else { return }
        let adding = addFileAttachments(urls, onlyWhileTakingIncomingFiles: true)
        Task {
            let unreached = await adding?.value ?? []
            appState.navigation.returnIncomingFiles(unreached, to: route)
            let handled = urls.filter { !unreached.contains($0) }
            await Task.detached(priority: .utility) { IncomingFileInbox.remove(handled) }.value
        }
    }

    private var composerDictationBinding: ComposerDictationBinding? {
        guard ComposerDictationSupport.isSupportedOS, composer.dictationPreferences.isEnabled else { return nil }
        return ComposerDictationBinding(
            state: composer.dictation.state,
            transcript: composer.dictation.transcript,
            onBegin: beginDictation,
            onDrag: { composer.dictation.updateDrag($0) },
            onEnd: { composer.dictation.endPress() },
            onCancel: { composer.dictation.cancel() },
            onStop: { composer.dictation.stopLocked() },
            sendsOnFinish: ComposerDictationPresentation.sendsOnFinish(
                isEditing: composer.editSession != nil,
                composerAtHoldStart: composer.dictationBaseline,
                composerNow: composerHoldSnapshot
            )
        )
    }

    private func beginDictation(keyboardLanguage: String?, locked: Bool) {
        // A second hold during locked dictation must not move the running
        // session's baseline.
        guard !composer.voiceRecorder.isActive, !composer.dictation.isActive else { return }
        voicePlayback.stop()
        let languages = DictationLocalePolicy.candidateIdentifiers(
            lastKeyboardLanguage: keyboardLanguage,
            activeKeyboardLanguages: UITextInputMode.activeInputModes.compactMap(\.primaryLanguage),
            preferredLanguages: Locale.preferredLanguages
        )
        composer.dictationBaseline = composerHoldSnapshot
        composer.dictation.begin(
            localeIdentifiers: languages,
            locked: locked,
            onFinish: finishDictation,
            onError: presentDictationError
        )
    }

    /// Dictation is the fast path: what was said goes out at once. Editing a
    /// sent message only fills the field, since saving is a separate decision.
    private var composerHoldSnapshot: ComposerHoldSnapshot {
        ComposerHoldSnapshot(
            draft: composer.draft,
            attachmentIDs: composer.mediaDrafts.map(\.id),
            replyTargetMessageIdHex: viewModel?.replyTargetMessageIdHex
        )
    }

    private func finishDictation(_ result: DictationResult) {
        let composerNow = composerHoldSnapshot
        let merged = DictationTextMerge.merged(draft: composer.draft, transcript: result.text)
        guard merged != composer.draft else {
            if !result.isComplete {
                appState.present(.error(L10n.string("Couldn't dictate")))
            }
            return
        }
        composer.draft = merged
        if !result.isComplete {
            appState.present(.warning(
                L10n.string("Dictation stopped early"),
                message: L10n.string("Check the message before sending.")
            ))
        }
        guard ComposerDictationPresentation.sendsOnFinish(
            isEditing: composer.editSession != nil,
            isComplete: result.isComplete,
            composerAtHoldStart: composer.dictationBaseline,
            composerNow: composerNow
        ) else { return }
        // The text stays in the composer; say why it wasn't sent.
        if composer.editSession == nil, composer.preparingAttachmentCount > 0 {
            appState.present(.warning(
                L10n.string("Message not sent yet"),
                message: L10n.string("Send it once the attachments finish preparing.")
            ))
            return
        }
        send()
    }

    private func presentDictationError(_ error: Error) {
        guard case DictationFailure.modelDownloading = error else {
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't dictate"), error: error))
            return
        }
        appState.present(.warning(L10n.string("Getting dictation ready"), message: error.localizedDescription))
        guard #available(iOS 26.0, *),
              composer.dictationInstallWatch == nil,
              let install = DictationModelInstaller.shared.currentInstall
        else { return }
        composer.dictationInstallWatch = Task { @MainActor in
            let status = await install.value
            composer.dictationInstallWatch = nil
            guard !Task.isCancelled else { return }
            switch status {
            case .ready:
                appState.present(.success(L10n.string("Dictation is ready")))
            case .failed:
                appState.present(.error(L10n.string("Couldn't download the speech model")))
            default:
                // Still downloading in iOS: the next hold reports it again.
                break
            }
        }
    }

    private func beginVoicePress() {
        guard !composer.dictation.isActive else { return }
        guard canBeginMediaSelection() else { return }
        voicePlayback.stop()
        composer.retireVoicePreparation()
        composer.voiceBaseline = composerHoldSnapshot
        composer.voiceRecorder.beginPress { error in
            appState.present(UserFacingError.toast(title: L10n.string("Couldn't record audio"), error: error))
        } onLimitReached: { result in
            addVoiceRecording(result)
        }
    }

    private func updateVoiceDrag(_ translation: CGSize) {
        composer.voiceRecorder.updateDrag(translation)
    }

    private func endVoicePress() {
        let shouldDismissKeyboard = composer.voiceRecorder.hasStartedRecording
        let result = composer.voiceRecorder.endPress()
        if shouldDismissKeyboard {
            dismissKeyboard()
        }
        guard let result else { return }
        addVoiceRecording(result, sendsWhenReady: true)
    }

    private func reviewLockedVoiceRecording() {
        guard let result = composer.voiceRecorder.stopLockedRecording() else { return }
        dismissKeyboard()
        addVoiceRecording(result, sendsWhenReady: false)
    }

    private func stopLockedVoiceRecording() {
        guard let result = composer.voiceRecorder.stopLockedRecording() else { return }
        dismissKeyboard()
        addVoiceRecording(result, sendsWhenReady: true)
    }

    private func cancelVoiceRecording() {
        let shouldDismissKeyboard = composer.voiceRecorder.hasStartedRecording
        composer.voiceRecorder.cancel()
        composer.retireVoicePreparation()
        if shouldDismissKeyboard {
            dismissKeyboard()
        }
    }

    private var currentVoicePreparationOrigin: VoiceRecordingPreparationOrigin {
        VoiceRecordingPreparationOrigin(
            accountRef: appState.activeAccountRef,
            groupIdHex: viewModel?.group.groupIdHex ?? chat.groupIdHex,
            runtimeGeneration: appState.runtimeGeneration
        )
    }

    /// A finished hold sends its recording, like dictation, unless something
    /// else changed the composer meanwhile; a locked Stop stages the recording
    /// into the existing playable audio draft for review before sending.
    private func addVoiceRecording(_ result: VoiceRecordingResult, sendsWhenReady: Bool = false) {
        composer.retireVoicePreparation()
        let generation = composer.voicePreparationGeneration
        let baseline = composer.voiceBaseline
        let origin = currentVoicePreparationOrigin
        let finishPreparing = composer.beginAttachmentPreparation(showsInStrip: false)
        composer.voicePreparationTask = Task { @MainActor in
            defer {
                finishPreparing()
                if composer.voicePreparationGeneration == generation {
                    composer.voicePreparationTask = nil
                }
            }
            do {
                guard !Task.isCancelled else {
                    try? FileManager.default.removeItem(at: result.url)
                    return
                }
                let attachment = try await MediaDraftProcessor.preparedVoiceAttachment(from: result)
                // Released before the send below, which would otherwise wait on this file.
                finishPreparing()
                let disposition = VoiceRecordingPreparationPolicy.disposition(
                    sendsWhenReady: sendsWhenReady,
                    isEditing: composer.editSession != nil,
                    originAtStart: origin,
                    originNow: currentVoicePreparationOrigin,
                    composerAtHoldStart: baseline,
                    composerNow: composerHoldSnapshot,
                    tokenMatches: !Task.isCancelled && composer.voicePreparationGeneration == generation
                )
                switch disposition {
                case .discardStale:
                    return
                case .stageForReview:
                    _ = try appendMediaDraft(attachment, draftAtHoldStart: baseline?.draft ?? "")
                case .stageAndSend:
                    if try appendMediaDraft(attachment, draftAtHoldStart: baseline?.draft ?? "") {
                        send()
                    }
                }
            } catch is CancellationError {
                try? FileManager.default.removeItem(at: result.url)
                return
            } catch {
                guard composer.voicePreparationGeneration == generation,
                      currentVoicePreparationOrigin == origin else { return }
                appState.present(UserFacingError.toast(title: L10n.string("Couldn't add attachment"), error: error))
            }
        }
    }

    private var remainingMediaDraftSlots: Int {
        max(0, MediaDraftProcessor.maxAttachmentCount - composer.mediaDrafts.count)
    }

    private func canBeginMediaSelection() -> Bool {
        // A custom emoji send in flight owns the composer until it settles.
        guard viewModel?.composerAdmitsNewAttachments != false, composerHasSavedDraft else { return false }
        guard let viewModel, viewModel.canAddMediaAttachments else {
            appState.present(.warning(L10n.string("Media is not available in this group")))
            return false
        }
        guard remainingMediaDraftSlots > 0 else {
            presentMaxAttachmentWarning()
            return false
        }
        return true
    }

    /// An attachment that finished preparing during an edit is refused with a
    /// notice: ending the edit restores the attachments from before it, and an
    /// audio draft clears the composer text, which is then the message being edited.
    private func admitsPreparedAttachments() -> Bool {
        guard composer.editSession == nil else {
            appState.present(.warning(L10n.string("Couldn't add attachment")))
            return false
        }
        return viewModel?.composerAdmitsNewAttachments != false && composerHasSavedDraft
    }

    @discardableResult
    private func appendMediaDraft(
        _ attachment: MediaDraftAttachment,
        draftAtHoldStart: String = ""
    ) throws -> Bool {
        guard admitsPreparedAttachments() else { return false }
        let kept = MediaDraftProcessor.draftsKept(composer.mediaDrafts, addingAudio: attachment.kind == .audio)
        guard kept.count < MediaDraftProcessor.maxAttachmentCount else {
            presentMaxAttachmentWarning()
            return false
        }
        guard MediaFileUploadLimit.admitting([attachment], alongside: kept).refused == 0 else {
            presentBatchLimitWarning()
            return false
        }
        composer.mediaDrafts = kept + [attachment]
        if attachment.kind == .audio {
            composer.draft = VoiceNoteDraftText.draftAfterAttaching(
                current: composer.draft,
                atHoldStart: draftAtHoldStart
            )
            dismissKeyboard()
            return true
        }
        requestComposerFocus()
        return true
    }

    private func removeMediaDraft(_ id: MediaDraftAttachment.ID) {
        composer.retireVoicePreparation()
        composer.mediaDrafts.removeAll { $0.id == id }
    }

    private func previewPreparedMedia(_ id: MediaDraftAttachment.ID) {
        composer.mediaSelection = ComposerMediaSelection(
            attachments: composer.mediaDrafts,
            initialItemID: id
        )
    }

    private func applyComposerMediaSelection(
        _ selection: ComposerMediaSelection,
        includedItemIDs: Set<MediaDraftAttachment.ID>
    ) {
        composer.mediaDrafts = selection.applying(
            includedItemIDs: includedItemIDs,
            to: composer.mediaDrafts
        )
    }

    private func presentBatchLimitWarning() {
        appState.present(UserFacingError.toast(
            title: L10n.string("Couldn't add attachment"),
            error: MediaFileUploadFailure.exceedsTransferLimit(attachmentCount: 2)
        ))
    }

    private func presentMaxAttachmentWarning() {
        appState.present(.warning(L10n.plural("You can send up to %lld attachments at once", Int64(MediaDraftProcessor.maxAttachmentCount))))
    }

    /// Opens a navigation epoch for the pop and dismisses input chrome once
    /// per gesture, remembering whether the composer was focused so a
    /// cancelled pop can put it back.
    private func beginPopTransition() -> Int? {
        guard let epoch = popTransition.begin(isComposerFocused: composer.isInputFocused)
        else { return nil }
        dismissKeyboard()
        return epoch
    }

    private func finishPopTransition(epoch: Int, isCancelled: Bool) {
        switch popTransition.finish(epoch: epoch, isCancelled: isCancelled) {
        case .ignored, .completed:
            break
        case .cancelled(let restoresComposerFocus):
            if restoresComposerFocus {
                requestComposerFocus()
            }
        }
    }

    /// The explicit back button holds the same invariant as the edge swipe:
    /// input chrome goes down before the pop, and nothing may raise it again.
    private func navigateBack() {
        if let epoch = beginPopTransition() {
            finishPopTransition(epoch: epoch, isCancelled: false)
        }
        if let chatDetailClose {
            chatDetailClose()
        } else {
            dismiss()
        }
    }

    /// A pop that has begun or completed owns the screen, so a queued focus
    /// request must not raise the keyboard behind the transition.
    private func requestComposerFocus() {
        guard !popTransition.isNavigating else { return }
        composer.focusRequest &+= 1
    }

    private func dismissKeyboard() {
        composer.dismissRequest &+= 1
        UIApplication.shared.sendAction(
            #selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil
        )
    }

    private func scheduleActionFrameMeasurementClear(rowFrameKey: String) {
        pendingActionFrameMeasurementClearTask?.cancel()
        pendingActionFrameMeasurementClearTask = Task { @MainActor in
            try? await Task.sleep(nanoseconds: Self.actionFrameMeasurementClearDelayNanoseconds)
            guard !Task.isCancelled, measuredActionRowFrameKey == rowFrameKey else { return }
            pendingActionsPresentation = nil
            measuredActionRowFrameKey = nil
            resumeComposerFocusAfterActions()
            pendingActionFrameMeasurementClearTask = nil
        }
    }

    private func cancelActionFrameMeasurement() {
        pendingActionFrameMeasurementClearTask?.cancel()
        pendingActionFrameMeasurementClearTask = nil
        pendingActionsPresentation = nil
        measuredActionRowFrameKey = nil
    }

    private func cancelPendingTimelineFollowUpWork() {
        messageNavigationGeneration &+= 1
        messageNavigationTask?.cancel()
        messageNavigationTask = nil
        cancelPendingBottomScroll()
        cancelPendingSearchMatchScroll()
        cancelActionFrameMeasurement()
        clearMentionHighlight()
    }

    private var currentOpenPerformance: ConversationOpenPerformance? {
        activeInPlacePerformance ?? openPerformance
    }

    private var hasPresentedNavigationOrSheet: Bool {
        showDetails
            || senderProfileTarget != nil
            || viewModel?.advisoryPrompter.prompt != nil
            || actionsTarget != nil
            || deleteTarget != nil
            || blockTarget != nil
            || failedSendTarget != nil
            || showBatchDeleteConfirmation
            || showStepDownDeclineConfirmation
            || longMessageTarget != nil
            || transcriptMedia != nil
            || emojiPickerTarget != nil
            || messageInfoTarget != nil
            || reactionDetailsTarget != nil
            || pollVotesTarget != nil
            || agentSessionControlsTarget != nil
            || agentSubagentThreadTarget != nil
            || forwardTarget != nil
            || forwardSelectionTarget != nil
            || reportTarget != nil
            || editHistoryTarget != nil
    }

    private func needsInitialTimelinePositioning(viewModel: ConversationViewModel) -> Bool {
        isInitialTimelinePositioning || (!isInitialTimelinePositionSettled && !viewModel.timeline.isEmpty)
    }

    private func isLocalContentVisibleForInPlacePerformance(viewModel: ConversationViewModel) -> Bool {
        viewModel.hasActiveWindowSubscription
            && viewModel.windowHeader != nil
            && !viewModel.isLoading
            && (viewModel.timeline.isEmpty || isInitialTimelinePositionSettled)
            && lastMeasuredLocalVisible
    }

    private func reportActiveInPlacePerformanceIfVisible(viewModel: ConversationViewModel) {
        guard let performance = activeInPlacePerformance,
              isLocalContentVisibleForInPlacePerformance(viewModel: viewModel)
        else { return }
        performance.rendered(
            local: true,
            composer: lastMeasuredComposerOutcome ?? nil,
            recorder: appState.productAnalytics
        )
    }

    private func handleInPlaceJump(_ jump: InPlaceChatJump) {
        guard let viewModel else { return }
        appState.navigation.clearInPlaceJump(id: jump.id)
        if activeInPlacePerformance !== jump.performance {
            activeInPlacePerformance?.finish(.cancelled, recorder: appState.productAnalytics)
        }
        activeInPlacePerformance = jump.performance
        showDetails = false
        senderProfileTarget = nil
        longMessageTarget = nil
        if isSelectingMessages {
            exitMessageSelection()
        }
        if viewModel.search.isActive {
            closeSearch()
        }
        reportActiveInPlacePerformanceIfVisible(viewModel: viewModel)
        let needsInitialPositioning = needsInitialTimelinePositioning(viewModel: viewModel)
        guard let messageIdHex = jump.messageIdHex else {
            messageNavigationTask?.cancel()
            messageNavigationTask = nil
            viewModel.supersedePendingConversationNavigation()
            messageNavigationGeneration &+= 1
            pendingInPlaceJumpMessageId = nil
            viewModel.openingMessageId = nil
            isAtTimelineBottom = true
            userMovedAwayFromTimelineBottom = false
            viewModel.followConversationLatest()
            if viewModel.hasActiveWindowSubscription {
                pendingScrollToBottomOnWindowReady = false
                if needsInitialPositioning {
                    requestInitialTimelinePosition(.latest(id: Self.timelineBottomID), viewModel: viewModel)
                } else {
                    composerSendBottomScrollRequest &+= 1
                }
            } else {
                pendingScrollToBottomOnWindowReady = true
            }
            return
        }
        pendingScrollToBottomOnWindowReady = false
        if viewModel.hasActiveWindowSubscription {
            pendingInPlaceJumpMessageId = nil
            if needsInitialPositioning {
                redirectInitialTimelinePosition(toMessageIdHex: messageIdHex, viewModel: viewModel)
            } else {
                navigateToTimelineMessage(messageIdHex, viewModel: viewModel)
            }
        } else {
            messageNavigationTask?.cancel()
            messageNavigationTask = nil
            messageNavigationGeneration &+= 1
            viewModel.prepareForInPlaceJump(to: messageIdHex)
            pendingInPlaceJumpMessageId = messageIdHex
        }
    }

    private func handleWindowSubscriptionReady() {
        guard let viewModel, viewModel.hasActiveWindowSubscription else { return }
        reportActiveInPlacePerformanceIfVisible(viewModel: viewModel)
        if pendingScrollToBottomOnWindowReady {
            pendingScrollToBottomOnWindowReady = false
            if needsInitialTimelinePositioning(viewModel: viewModel) {
                requestInitialTimelinePosition(.latest(id: Self.timelineBottomID), viewModel: viewModel)
            } else {
                composerSendBottomScrollRequest &+= 1
            }
            return
        }
        flushDeferredInPlaceJumpIfReady()
    }

    private func flushDeferredInPlaceJumpIfReady() {
        guard let messageIdHex = pendingInPlaceJumpMessageId,
              let viewModel,
              viewModel.hasActiveWindowSubscription
        else { return }
        pendingInPlaceJumpMessageId = nil
        if needsInitialTimelinePositioning(viewModel: viewModel) {
            redirectInitialTimelinePosition(toMessageIdHex: messageIdHex, viewModel: viewModel)
        } else {
            navigateToTimelineMessage(messageIdHex, viewModel: viewModel)
        }
    }

    private func redirectInitialTimelinePosition(
        toMessageIdHex messageIdHex: String,
        viewModel: ConversationViewModel
    ) {
        messageNavigationTask?.cancel()
        viewModel.supersedePendingConversationNavigation()
        messageNavigationGeneration &+= 1
        if let itemId = timelineItemId(forMessageIdHex: messageIdHex, viewModel: viewModel) {
            viewModel.openingMessageId = messageIdHex
            requestInitialTimelinePosition(.item(id: itemId, anchor: .center), viewModel: viewModel)
            return
        }
        viewModel.openingMessageId = messageIdHex
        didRequestInitialTimelinePosition = true
        pendingInitialPositionTarget = nil
        initialPositionRequest.generation &+= 1
        let generation = messageNavigationGeneration
        messageNavigationTask = Task { @MainActor in
            defer {
                if messageNavigationGeneration == generation {
                    messageNavigationTask = nil
                }
            }
            await viewModel.jumpToConversationMessage(messageIdHex)
            guard !Task.isCancelled, messageNavigationGeneration == generation else { return }
            if let itemId = timelineItemId(forMessageIdHex: messageIdHex, viewModel: viewModel) {
                if !isInitialTimelinePositionSettled {
                    requestInitialTimelinePosition(.item(id: itemId, anchor: .center), viewModel: viewModel)
                } else {
                    navigateToTimelineMessage(messageIdHex, viewModel: viewModel)
                }
                return
            }
            if !isInitialTimelinePositionSettled {
                requestInitialTimelinePosition(.latest(id: Self.timelineBottomID), viewModel: viewModel)
            }
            appState.present(.warning(L10n.string("Original message is no longer available")))
        }
    }

    private func navigateToTimelineMessage(
        _ messageIdHex: String,
        viewModel: ConversationViewModel,
        landsOnUnreadDivider: Bool = false,
        onUnavailable: (() -> Void)? = nil
    ) {
        messageNavigationTask?.cancel()
        viewModel.supersedePendingConversationNavigation()
        messageNavigationGeneration &+= 1
        let generation = messageNavigationGeneration
        messageNavigationTask = Task { @MainActor in
            let viewportToken = beginTimelineNavigation()
            defer {
                endTimelineNavigation(viewportToken)
                if messageNavigationGeneration == generation {
                    messageNavigationTask = nil
                }
            }

            if viewModel.record(for: messageIdHex) != nil {
                messageNavigationTarget = navigationTarget(messageIdHex, viewModel: viewModel,
                    landsOnUnreadDivider: landsOnUnreadDivider)
                return
            }

            await viewModel.jumpToConversationMessage(messageIdHex)
            guard !Task.isCancelled else { return }
            if viewModel.record(for: messageIdHex) != nil {
                messageNavigationTarget = navigationTarget(messageIdHex, viewModel: viewModel,
                    landsOnUnreadDivider: landsOnUnreadDivider)
                return
            }

            onUnavailable?()
            appState.present(.warning(L10n.string("Original message is no longer available")))
        }
    }

    private func navigationTarget(
        _ messageIdHex: String,
        viewModel: ConversationViewModel,
        landsOnUnreadDivider: Bool
    ) -> MessageNavigationTarget {
        let rowID = viewModel.displayID(for: messageIdHex)
        guard landsOnUnreadDivider else {
            return MessageNavigationTarget(scrollID: rowID, rowID: rowID, anchor: .center)
        }
        // The divider is laid out with its message, so the message's top is the divider's.
        return MessageNavigationTarget(scrollID: rowID, rowID: rowID, anchor: .top)
    }

    // MARK: - In-conversation search

    @ViewBuilder
    private var searchBarInset: some View {
        if let viewModel, viewModel.search.isActive {
            ConversationSearchBar(
                search: viewModel.search,
                onClose: { closeSearch() }
            )
        }
    }

    private func closeSearch() {
        cancelPendingSearchMatchScroll()
        viewModel?.search.end()
    }

    /// Jump the timeline to a search match. Deferred through a cancellable
    /// main-actor task like the bottom-follow coordinator, and any queued
    /// bottom-follow is cancelled so it cannot race the targeted jump.
    private func scheduleSearchMatchScroll(
        to itemId: String,
        rowID: String? = nil,
        anchor: UnitPoint = .center,
        proxy: ScrollViewProxy
    ) {
        cancelPendingBottomScroll()
        finishTimelineJump()
        let viewportToken = beginTimelineNavigation()
        if let model = viewModel, let id = model.protocolID(forDisplayID: rowID ?? itemId) {
            model.setVisibleConversationAnchor(id)
        }
        userMovedAwayFromTimelineBottom = true
        pendingSearchMatchScrollTask?.cancel()
        pendingSearchMatchScrollTask = Task { @MainActor in
            await Task.yield()
            guard !Task.isCancelled else {
                endTimelineNavigation(viewportToken)
                return
            }
            pendingSearchMatchScrollTask = nil
            isAtTimelineBottom = false
            userMovedAwayFromTimelineBottom = true
            // The timeline knows only an estimated position for a row it has not
            // laid out, and an animated scroll would end on that estimate.
            guard conversationViewport.isLaidOut(rowID ?? itemId) else {
                scrollTo(itemId, proxy: proxy, anchor: anchor)
                timelineJumpAwaitingRow = TimelineJumpAwaitingRow(
                    itemID: itemId, rowID: rowID ?? itemId, anchor: anchor, token: viewportToken)
                return
            }
            withAnimation(.smooth(duration: 0.2), completionCriteria: .logicallyComplete) {
                proxy.scrollTo(itemId, anchor: anchor)
            } completion: {
                endTimelineNavigation(viewportToken)
            }
        }
    }

    /// A page landing while a jump is in flight would move the rows it is aiming at.
    private var isNavigatingTimeline: Bool {
        timelineNavigations > 0 || messageNavigationTarget != nil
    }

    private func beginTimelineNavigation() -> UUID {
        timelineNavigations += 1
        return conversationViewport.beginProgrammaticScroll()
    }

    private func endTimelineNavigation(_ token: UUID) {
        timelineNavigations = max(0, timelineNavigations - 1)
        conversationViewport.endProgrammaticScroll(token)
    }

    /// Ends the jump once its row appears, or, with no row, when the reader
    /// scrolls or another jump takes over before it does.
    private func finishTimelineJump(reaching rowID: String? = nil) {
        guard let jump = timelineJumpAwaitingRow, rowID == nil || rowID == jump.rowID else { return }
        timelineJumpAwaitingRow = nil
        endTimelineNavigation(jump.token)
    }

    /// A page requested before the jump can still land under it and move the
    /// rows it was aimed at. Aims again once they render, or ends the jump if
    /// its row is gone.
    private func reaimTimelineJump(proxy: ScrollViewProxy, viewModel: ConversationViewModel) {
        guard let jump = timelineJumpAwaitingRow else { return }
        guard viewModel.timeline.contains(where: { $0.id == jump.rowID }) else {
            finishTimelineJump()
            return
        }
        scheduleSearchMatchScroll(to: jump.itemID, rowID: jump.rowID, anchor: jump.anchor, proxy: proxy)
    }

    private func cancelPendingSearchMatchScroll() {
        pendingSearchMatchScrollTask?.cancel()
        pendingSearchMatchScrollTask = nil
        finishTimelineJump()
    }

    // MARK: - Message selection

    private func selectedMessageRecords(viewModel: ConversationViewModel) -> [AppMessageRecordFfi] {
        viewModel.timeline.compactMap { item in
            guard case .message(let record, _) = item.kind,
                  selectedMessageIds.contains(record.messageIdHex)
            else { return nil }
            return record
        }
    }

    private func beginMessageSelection(with record: AppMessageRecordFfi) {
        guard !record.messageIdHex.isEmpty else { return }
        cancelEdit()
        viewModel?.replyingTo = nil
        dismissKeyboard()
        isSelectingMessages = true
        selectedMessageIds = [record.messageIdHex]
        Haptics.tap()
    }

    private func toggleMessageSelection(_ messageIdHex: String) {
        guard isSelectingMessages, !messageIdHex.isEmpty else { return }
        if selectedMessageIds.contains(messageIdHex) {
            selectedMessageIds.remove(messageIdHex)
        } else {
            selectedMessageIds.insert(messageIdHex)
        }
        Haptics.tap()
    }

    private func exitMessageSelection() {
        batchDeleteOperationID = nil
        isSelectingMessages = false
        selectedMessageIds.removeAll()
        showBatchDeleteConfirmation = false
    }

    private func pruneMessageSelection(viewModel: ConversationViewModel) {
        guard isSelectingMessages else { return }
        let availableIds = Set(viewModel.timeline.compactMap { item -> String? in
            guard case .message(let record, _) = item.kind else { return nil }
            return record.messageIdHex
        })
        selectedMessageIds.formIntersection(availableIds)
    }

    private func deleteSelectedMessages() {
        guard let viewModel, !batchDeleteInFlight else { return }
        let records = selectedMessageRecords(viewModel: viewModel)
        guard MessageSelectionPolicy.canDelete(
            selectedCount: records.count,
            allDeletable: records.allSatisfy {
                // Must stay in lockstep with the selection bar's gate — a
                // divergence turns an enabled Delete into a silent no-op.
                viewModel.deleteCapability(for: $0).canDeleteForEveryone
                    && !viewModel.isDeleted($0.messageIdHex)
            }
        ) else { return }

        let operationID = UUID()
        batchDeleteOperationID = operationID
        Task { @MainActor in
            for record in records {
                guard !Task.isCancelled else { break }
                _ = await viewModel.deleteMessageForEveryone(record)
            }
            guard batchDeleteOperationID == operationID else { return }
            batchDeleteOperationID = nil
            exitMessageSelection()
        }
    }

    @ViewBuilder
    private func messageDeleteSupportingText(
        for record: AppMessageRecordFfi,
        viewModel: ConversationViewModel
    ) -> some View {
        let capability = viewModel.deleteCapability(for: record)
        switch MessageDeletePresentation.supportingCopy(
            capability: capability,
            isMine: viewModel.isMessageMine(record)
        ) {
        case .chooseScope:
            Text("Choose whether to remove this message only from this device or for everyone.")
        case .localOnly:
            Text("This message can only be removed from this device.")
        case .moderation:
            Text("As a group admin, you can remove this message for everyone.")
                + Text(verbatim: " ") + Text("Older clients may retain this message.")
        }
    }

    // MARK: - Message actions presentation

    private func beginActionsPresentation(
        for record: AppMessageRecordFfi,
        status: MessageStatus,
        rowId: String,
        rowFrameKey: String,
        pressedSurface: MessageActionSurface? = nil
    ) {
        if record.messageIdHex.isEmpty, status == .failed {
            failedSendTarget = FailedSendTarget(rowId: rowId)
            return
        }
        if let readingID = speech.readingID, readingID != record.messageIdHex { speech.stopReading() }
        if composer.isInputFocused {
            composer.focusSuspendedForActions = true
            dismissKeyboard()
        }
        pendingActionsPresentation = PendingActionsPresentation(
            record: record,
            status: status,
            rowId: rowId,
            rowFrameKey: rowFrameKey, pressedSurface: pressedSurface
        )
        measuredActionRowFrameKey = rowFrameKey
        scheduleActionFrameMeasurementClear(rowFrameKey: rowFrameKey)
    }

    private func resumeComposerFocusAfterActions() {
        guard composer.focusSuspendedForActions else { return }
        composer.focusSuspendedForActions = false
        requestComposerFocus()
    }

    private func completePendingActionsPresentationIfMeasured(_ preferences: [RowFramePreference]) {
        guard let key = measuredActionRowFrameKey,
              let sourceFrame = preferences.first(where: { $0.key == key && $0.part == .row })?.frame else { return }
        let bodySize = preferences.first { $0.key == key && $0.part == .body }?.frame?.size
        var documents: [String: LiftedDocumentDetails] = [:]
        for value in preferences where value.key == key {
            if case .document(let details) = value.part { documents[details.id] = details }
        }
        // The row may move while the menu is open, for example when the keyboard closes.
        if actionsTarget != nil {
            actionsReturnGeometry = (sourceFrame, bodySize, documents)
            return
        }
        guard let pending = pendingActionsPresentation, pending.rowFrameKey == key,
              let bubbleFrame = preferences.first(where: { $0.key == key && $0.part == .bubble })?.frame else { return }
        pendingActionFrameMeasurementClearTask?.cancel()
        pendingActionFrameMeasurementClearTask = nil
        pendingActionsPresentation = nil
        actionsReturnGeometry = (sourceFrame, bodySize, documents)
        actionsPhase = .source
        actionsTarget = ActionsTarget(record: pending.record, status: pending.status, rowId: pending.rowId,
                                     sourceFrame: sourceFrame, bubbleFrame: bubbleFrame,
                                     bodySize: bodySize,
                                     pressedSurface: pending.pressedSurface)
    }

    private func dismissActions(resumingComposerFocus: Bool = false) {
        guard let target = actionsTarget, actionsPhase != .returning else { return }
        withAnimation(MessageActionsPresentation.returnAnimation(reduceMotion: reduceTranscriptMotion),
                      completionCriteria: .logicallyComplete) {
            actionsPhase = .returning
        } completion: {
            guard actionsTarget?.id == target.id else { return }
            speech.checkedVoice = nil
            actionsTarget = nil
            measuredActionRowFrameKey = nil
            actionsReturnGeometry = nil
        }
        if resumingComposerFocus { resumeComposerFocusAfterActions() }
        else { composer.focusSuspendedForActions = false }
    }

    private var actionTargetUnavailable: Bool {
        guard let target = actionsTarget else { return false }
        guard let viewModel, let rowID = target.rowId else { return true }
        return viewModel.isDeleted(target.record.messageIdHex) || !viewModel.timeline.contains { $0.id == rowID }
    }

    @ViewBuilder
    private var messageActionsOverlay: some View {
        if let viewModel,
           let target = actionsTarget,
           let rowId = target.rowId,
           let sourceGlobalFrame = target.sourceFrame,
           let bubbleGlobalFrame = target.bubbleFrame,
           let item = viewModel.timeline.first(where: { $0.id == rowId }) {
            GeometryReader { proxy in
                let containerGlobalFrame = proxy.frame(in: .global)
                let sourceFrame = sourceGlobalFrame.offsetBy(
                    dx: -containerGlobalFrame.minX,
                    dy: -containerGlobalFrame.minY
                )
                let returnFrame = (actionsReturnGeometry?.row ?? sourceGlobalFrame).offsetBy(
                    dx: -containerGlobalFrame.minX, dy: -containerGlobalFrame.minY)
                let presented = actionsPhase == .presented
                let rowFrame = actionsPhase == .returning ? returnFrame : sourceFrame
                let bodySize = actionsPhase == .returning ? actionsReturnGeometry?.body ?? target.bodySize : target.bodySize
                let canInteract = viewModel.offersSendActions
                let openGIF = viewModel.firstGalleryGIF(in: item).map { gif in
                    let mediaTarget = TranscriptMediaTarget(item: gif, scope: .init(viewModel, appState: appState),
                        initialData: nil, row: item, media: viewModel.mediaItems(for: item), gifRowID: rowId)
                    return {
                        dismissActions()
                        guard mediaTarget.scope.isCurrent(self.viewModel, appState: appState),
                              let current = viewModel.timeline.first(where: { $0.id == rowId }),
                              !viewModel.isDeleted(target.record.messageIdHex),
                              viewModel.firstGalleryGIF(in: current)?.id == gif.id else { return }
                        mediaOpenIntent.invalidate()
                        transcriptMedia = TranscriptMediaSession(mediaTarget)
                    }
                }
                let actionCount = messageActionCount(
                    for: target.record,
                    status: target.status,
                    rowId: rowId, canOpenGIF: openGIF != nil,
                    viewModel: viewModel
                )
                let actionMenuHeight = MessageActionsPresentation.visibleActionHeight(
                    actionCount: actionCount, containerHeight: proxy.size.height, showsReactions: canInteract
                )
                let outgoing = viewModel.isMessageMine(target.record)
                let alignsRight = layoutDirection == .leftToRight ? outgoing : !outgoing
                let bubbleEdge = alignsRight ? bubbleGlobalFrame.maxX : bubbleGlobalFrame.minX
                let liftedEdge = bubbleEdge - containerGlobalFrame.minX
                let layout = MessageActionsOverlayLayout.resolve(
                    sourceFrame: sourceFrame,
                    containerHeight: proxy.size.height,
                    actionMenuHeight: actionMenuHeight,
                    showsReactions: canInteract, bodyHeight: target.bodySize?.height
                )
                // An excerpt has different text and may represent a row several screens tall.
                // Crossfade it in place so its text, bubble and menu stay together.
                let isExcerpt = layout.excerptBodyHeight != nil
                let usesPreviewPosition = isExcerpt || presented || reduceTranscriptMotion
                // Only the visible part of a scrolled row lifts above the transcript.
                // Include the settled preview when the menu places it beyond that viewport.
                let viewport = conversationViewport.visibleFrameInWindow?.offsetBy(
                    dx: -containerGlobalFrame.minX, dy: -containerGlobalFrame.minY) ?? CGRect(origin: .zero, size: proxy.size)
                let clipTop = usesPreviewPosition ? min(viewport.minY, layout.previewCenterY - layout.previewHeight / 2) : viewport.minY
                let clipBottom = usesPreviewPosition ? max(viewport.maxY, layout.previewCenterY + layout.previewHeight / 2) : viewport.maxY
                let selectedReaction = viewModel.reactions(for: target.record.messageIdHex)
                    .first(where: \.mine)?.emoji
                let displayedReactionCount = appState.quickReactions.count
                    + (selectedReaction.map { appState.quickReactions.contains($0) ? 0 : 1 } ?? 0)
                    + 1 // More button.
                let reactionWidth = MessageActionsPresentation.reactionWidth(
                    itemCount: displayedReactionCount,
                    maximumWidth: max(
                        0,
                        proxy.size.width - MessageActionsPresentation.horizontalMargin * 2
                    )
                )
                let surfaceWidth = canInteract ? max(MessageActionsPresentation.menuWidth, reactionWidth) : MessageActionsPresentation.menuWidth
                let menuCenterX = MessageActionsPresentation.menuCenterX(
                    bubbleEdge: liftedEdge, alignsRight: alignsRight,
                    surfaceWidth: surfaceWidth, containerWidth: proxy.size.width)
                let surfaceCenterX = layoutDirection == .rightToLeft ? proxy.size.width - menuCenterX : menuCenterX
                let previewOffsetY = usesPreviewPosition ? 0 : rowFrame.midY - layout.previewCenterY
                let actionPanelCenterY = layout.groupTop + layout.groupHeight - actionMenuHeight / 2 + previewOffsetY
                let menu = actionsMenu(
                    for: target.record,
                    status: target.status,
                    rowId: rowId,
                    alignsTrailing: outgoing,
                    surfaceWidth: surfaceWidth,
                    maximumActionHeight: actionMenuHeight, onOpenGIF: openGIF,
                    viewModel: viewModel
                )
                ZStack {
                    Rectangle()
                        .fill(.regularMaterial)
                        .overlay(Color.primary.opacity(presented ? 0.08 : 0))
                        .opacity(presented ? 1 : 0)
                        .animation(.easeOut(duration: reduceTranscriptMotion ? 0.15 : (presented ? 0.21 : 0.25)), value: presented)
                        .ignoresSafeArea()
                        .contentShape(.rect)
                        .onTapGesture { dismissActions(resumingComposerFocus: true) }

                    if canInteract {
                        menu.reactionRow
                            .environment(\.customEmojiStore, viewModel.customEmojiStore)
                            .environment(\.allowsAutomaticMediaLoads, viewModel.allowsAutomaticMediaLoads)
                            .frame(width: surfaceWidth, alignment: outgoing ? .trailing : .leading)
                            .position(x: surfaceCenterX, y: layout.groupTop + MessageActionsPresentation.reactionHeight / 2)
                            .allowsHitTesting(presented)
                    }

                    messageBubble(
                        for: item,
                        record: target.record,
                        status: target.status,
                        viewModel: viewModel,
                        showsSenderIdentity: !viewModel.groupDisplay.isDirectMessage,
                        usesSelectionLayout: actionsPhase == .returning && isSelectingMessages
                    )
                    .environment(\.copyMessageLink, MessageLinkCopyAction(presenting: appState))
                    .environment(\.liftedDocuments, actionsReturnGeometry?.documents ?? [:])
                    .environment(\.messageActionBodySize, layout.excerptBodyHeight.flatMap { height in
                        bodySize.map { CGSize(width: $0.width, height: height) }
                    })
                    .environment(\.pressedMessageActionSurface, actionsPhase == .source && !isExcerpt ? target.pressedSurface : nil)
                    .frame(width: rowFrame.width, height: isExcerpt ? layout.previewHeight : rowFrame.height, alignment: .top)
                    .messageActionsPreviewTruncation(
                        contentHeight: isExcerpt || presented ? layout.previewHeight : rowFrame.height,
                        isTruncated: layout.previewIsTruncated
                    )
                    .position(x: layoutDirection == .rightToLeft ? proxy.size.width - rowFrame.midX : rowFrame.midX,
                              y: usesPreviewPosition ? layout.previewCenterY : rowFrame.midY)
                    .shadow(color: .black.opacity(presented ? 0.2 : 0), radius: 12, y: 4)
                    .opacity((isExcerpt || reduceTranscriptMotion) && !presented ? 0 : 1)
                    .mask {
                        Rectangle()
                            .frame(height: max(0, clipBottom - clipTop))
                            .position(x: proxy.size.width / 2, y: (clipTop + clipBottom) / 2)
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)

                    menu
                        .position(x: surfaceCenterX, y: actionPanelCenterY)
                        .allowsHitTesting(presented)
                }
                .onChange(of: proxy.size.width) {
                    // A held message is anchored to a snapshot of the row and bubble before the lift.
                    guard actionsTarget?.id == target.id else { return }
                    actionsTarget = nil
                    actionsReturnGeometry = nil
                    cancelActionFrameMeasurement()
                    resumeComposerFocusAfterActions()
                }
                .onChange(of: isExcerpt) { _, needsExcerpt in
                    actionsCrossfadeExcerpt = needsExcerpt
                }
                .onAppear {
                    guard actionsPhase == .source else { return }
                    actionsCrossfadeExcerpt = isExcerpt
                    withAnimation(MessageActionsPresentation.openAnimation(reduceMotion: reduceTranscriptMotion)) {
                        actionsPhase = .presented
                    }
                }
            }
            .task(id: voiceAvailabilityRequest(for: item, in: viewModel)) {
                await checkVoiceAvailability(for: target.record, in: viewModel)
            }
            .ignoresSafeArea(.keyboard, edges: .bottom)
            .transition(.identity)
            .allowsHitTesting(actionsPhase != .returning)
            .accessibilityElement(children: .contain)
            .accessibilityAction(.escape) { dismissActions(resumingComposerFocus: true) }
        }
    }

    private var speechScope: ConversationSpeech.Scope {
        .init(route: .init(groupID: chat.groupIdHex, modelID: viewModel.map(ObjectIdentifier.init),
                           account: appState.activeAccountRef, runtimeGeneration: appState.runtimeGeneration),
              revision: AttachmentPresentationState.shared.revision)
    }

    private func voiceAvailabilityRequest(for item: TimelineItem, in model: ConversationViewModel) -> ConversationSpeech.VoiceRequest {
        let audio: MessageMediaAttachment?
        if case .message(let target, _) = item.kind, let row = speechRow(target.messageIdHex, in: model),
           case .message(let record, _) = row.kind,
           MessageSpeechPresentation.hasBlankText(record) || speech.transcripts[record.messageIdHex] != nil {
            audio = recordingAttachment(id: record.messageIdHex, in: model)
        } else {
            audio = nil
        }
        return .init(scope: speechScope, messageID: item.id, attachmentID: audio?.id,
                                        target: audio?.localTarget, sourceHint: audio?.sourceHint)
    }

    private func revalidateSpeech(in scope: ConversationSpeech.Scope) async {
        guard let model = viewModel, scope == speechScope else { return }
        await speech.revalidate(in: scope) { id, recording in
            await retainedRecording(recording, id: id, model: model, scope: scope)
        }
    }

    private func retainedRecording(_ recording: ConversationSpeech.Recording, id: String, model: ConversationViewModel,
                                   scope: ConversationSpeech.Scope) async -> Bool? {
        guard scope == speechScope, viewModel === model, !Task.isCancelled else { return nil }
        guard let media = recordingAttachment(id: id, in: model), recording.matches(media) else { return false }
        let lookup = await LocalVoiceAttachment.check(media, group: chat.groupIdHex, app: appState)
        guard scope == speechScope, viewModel === model, !Task.isCancelled else { return nil }
        return VoiceTranscriptionCheck.retained(lookup.map(\.target), recording: recording, media: recordingAttachment(id: id, in: model))
    }

    private func speechRow(_ id: String, in model: ConversationViewModel) -> TimelineItem? {
        guard !id.isEmpty, !model.isDeleted(id), let index = model.timelineStore.timelineIndex(forMessageIdHex: id),
              model.timeline.indices.contains(index) else { return nil }
        return model.timeline[index]
    }

    private func recordingAttachment(id: String, in model: ConversationViewModel) -> MessageMediaAttachment? {
        guard let row = speechRow(id, in: model), case .message(let record, _) = row.kind else { return nil }
        return MessageSpeechPresentation.receivedAudio(for: record, myAccountID: model.myAccountId, media: model.mediaItems(for: row))
    }

    private func voiceTranscriptDisplay(for record: AppMessageRecordFfi, in model: ConversationViewModel) -> VoiceTranscriptDisplay? {
        let id = record.messageIdHex
        if speech.transcribingID == id { return .transcribing }
        guard let transcript = speech.transcripts[id], transcript.recording.matches(recordingAttachment(id: id, in: model)) else { return nil }
        return transcript.display(in: speechScope)
    }

    private func speechActions(for target: AppMessageRecordFfi, in model: ConversationViewModel) -> [MessageSpeechAction] {
        let id = target.messageIdHex
        guard self.viewModel === model, let row = speechRow(id, in: model),
              case .message(let record, _) = row.kind else { return [] }
        let media = model.mediaItems(for: row)
        var voiceActions: [MessageSpeechAction] = []
        if let audio = MessageSpeechPresentation.receivedAudio(for: record, myAccountID: model.myAccountId, media: media) {
            let transcript = speech.transcripts[id]
            let verified = transcript?.isVerified(in: speechScope) == true && transcript?.recording.matches(audio) == true
            let supportsTranscription: Bool = if #available(iOS 26, *) { true } else { false }
            voiceActions = MessageSpeechPresentation.voiceActions(for: record, isTranscribing: speech.transcribingID == id,
                transcriptVisible: verified ? transcript?.visible : nil,
                supportsTranscription: supportsTranscription)
        }
        if speech.readingID == id { return [.stop] + voiceActions }
        func standaloneEmoji() -> Bool {
            guard media.isEmpty, model.replyPreview(for: record) == nil else { return false }
            return SingleCustomEmojiMessagePresentation.shortcode(in: record.plaintext, resolvable: model.customEmoji(for: row).shortcodes) != nil
        }
        func hasSpokenText() -> Bool {
            guard !record.contentTokens.blocks.isEmpty, !TranscriptMessagePreview.exceedsInlineLimit(record.plaintext) else { return true }
            return (model.markdownDisplayBlocks(for: row) ?? []).contains { block in
                block.textFields(for: .body).contains { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            }
        }
        return MessageSpeechPresentation.textActions(for: record, myAccountID: model.myAccountId,
                                                     standaloneEmoji: standaloneEmoji(), hasSpokenText: hasSpokenText()) + voiceActions
    }

    private func checkVoiceAvailability(for target: AppMessageRecordFfi, in model: ConversationViewModel) async {
        let scope = speechScope
        speech.checkedVoice = nil
        guard #available(iOS 26, *), self.viewModel === model, let row = speechRow(target.messageIdHex, in: model),
              case .message(let record, _) = row.kind,
              let audio = recordingAttachment(id: record.messageIdHex, in: model) else { return }
        let request = voiceAvailabilityRequest(for: row, in: model)
        guard request.attachmentID != nil else { return }
        func isCurrent() -> Bool {
            !Task.isCancelled && self.viewModel === model && actionsPhase != .returning
                && actionsTarget?.record.messageIdHex == record.messageIdHex && request == voiceAvailabilityRequest(for: row, in: model)
        }
        let wasVerified = speech.transcripts[record.messageIdHex]?.isVerified(in: scope) == true
        let lookup = await LocalVoiceAttachment.check(audio, group: chat.groupIdHex, app: appState)
        guard isCurrent() else { return }
        if let transcript = speech.transcripts[record.messageIdHex] {
            let held = VoiceTranscriptionCheck.retained(lookup.map(\.target), recording: transcript.recording, media: audio)
            speech.updateRetention(held, id: record.messageIdHex, recording: transcript.recording, scope: scope, wasVerified: wasVerified)
            if held == true { return }
        }
        let hasModel: Bool
        if case .success = lookup {
            hasModel = await LocalVoiceRecognition.recognizer() != nil
            guard isCurrent() else { return }
        } else {
            hasModel = false
        }
        speech.checkedVoice = (request, VoiceTranscriptionCheck.availability(of: lookup, hasInstalledModel: hasModel))
    }

    private func performSpeechAction(_ action: MessageSpeechAction, for record: AppMessageRecordFfi, in model: ConversationViewModel) {
        let id = record.messageIdHex
        guard let row = speechRow(id, in: model), case .message(let current, _) = row.kind,
              speechActions(for: current, in: model).contains(action) else { return }
        let checked = speech.checkedVoice
        if action == .transcribe {
            if speech.transcribingID != nil {
                dismissActions(resumingComposerFocus: true)
                appState.present(.warning(L10n.string("Wait for the current transcription to finish.")))
                return
            }
            guard checked?.request == voiceAvailabilityRequest(for: row, in: model) else { return }
        }
        dismissActions(resumingComposerFocus: true)
        switch action {
        case .read:
            speech.read(markdown: model.copyBody(of: current), id: id, sourceText: current.plaintext) {
                appState.present(.warning(L10n.string("This message has no text to read aloud.")))
            }
        case .stop: speech.stopReading()
        case .show, .hide: speech.setTranscriptVisible(action == .show, id: id)
        case .copy:
            if case .text(let text) = voiceTranscriptDisplay(for: current, in: model) {
                SensitiveClipboard.copyLocalOnly(text)
                Haptics.tap()
            }
        case .transcribe:
            guard let checked else { return }
            switch checked.result {
            case .failure(let issue):
                appState.present(.warning(issue.message))
            case .success(let source):
                guard let attachmentID = checked.request.attachmentID else { return }
                let recording = ConversationSpeech.Recording(displayID: attachmentID, target: source.target)
                guard recording.matches(recordingAttachment(id: id, in: model)) else { return }
                let openingScope = checked.request.scope
                speech.transcribe(id: id, recording: recording, scope: openingScope, data: {
                    guard self.viewModel === model, speechScope == openingScope,
                          recording.matches(recordingAttachment(id: id, in: model)) else { throw CancellationError() }
                    return try await source.data(in: appState)
                }, isCurrent: {
                    viewModel === model && speechScope.route == openingScope.route
                        && recording.matches(recordingAttachment(id: id, in: model))
                }, onError: { appState.present(.warning(L10n.string("Couldn’t transcribe this recording."))) })
            }
        case .transcribing: break
        }
    }

    private func pruneSpeech(in model: ConversationViewModel) {
        speech.prune(currentText: { id in
            guard let row = speechRow(id, in: model), case .message(let record, _) = row.kind else { return nil }
            return record.plaintext
        }, audioMatches: { id, recording in
            recording.matches(recordingAttachment(id: id, in: model))
        })
    }

    private func messageActionCount(
        for record: AppMessageRecordFfi,
        status: MessageStatus,
        rowId: String,
        canOpenGIF: Bool,
        viewModel: ConversationViewModel
    ) -> Int {
        MessageActionsPresentation.actionCount(
            canRetry: MessageRetryPresentation.isAvailable(
                status: status,
                hasRetryableSend: viewModel.canRetryFailedSend(rowId: rowId)
            ),
            canInteract: viewModel.offersSendActions,
            canCopy: MessagePreview.canCopyFromMessageMenu(record),
            canForward: MessageForwardingPolicy.forwardableText(for: record) != nil,
            canEdit: MessageEditingPolicy.canEdit(
                record,
                isDeleted: viewModel.isDeleted(record.messageIdHex),
                canSendMessages: viewModel.offersSendActions,
                myAccountId: viewModel.myAccountId
            ),
            canViewEditHistory: viewModel.hasEditHistory(record.messageIdHex),
            canDelete: viewModel.deleteCapability(for: record).canDelete,
            canReport: viewModel.canReport(record),
            canBlock: canBlockAuthor(of: record, viewModel: viewModel),
            canViewVotes: canViewPollVotes(for: record, viewModel: viewModel),
            canOpenGIF: canOpenGIF, speechActionCount: speechActions(for: record, in: viewModel).count
        )
    }

    private func canBlockAuthor(of record: AppMessageRecordFfi, viewModel: ConversationViewModel) -> Bool {
        viewModel.canBlockAuthor(of: record)
            && MessageActionsReconnect.offersBlock(
                canMutate: blockedUsers.canMutate, isLoaded: blockedUsers.isLoaded,
                hasPendingChange: blockedUsers.isSaving || blockedUsers.uncertainIntent != nil
            )
            && BlockedUsersPresentation.canBlock(
                targetAccountIdHex: record.sender,
                activeAccountIdHex: appState.activeAccount?.accountIdHex
            )
            && !blockedUsers.isConfirmedBlocked(record.sender, accountRef: appState.activeAccountRef)
    }

    /// Blocks through the live subscription this screen owns. A report goes
    /// to the White Noise team only once the block is confirmed.
    private func blockAuthor(of record: AppMessageRecordFfi, reporting: Bool) {
        guard let author = Hex.normalized32Bytes(record.sender),
              let accountRef = draftAccountRef else { return }
        Task {
            // `setBlocked` blocks for whichever profile is active when it runs,
            // so a profile switch while the dialog was open must not block there.
            guard appState.activeAccountRef == accountRef else { return }
            await blockedUsers.setBlocked(true, userId: author, using: appState)
            guard appState.activeAccountRef == accountRef else { return }
            // The message menu has no inline row to show the model's error.
            // The block list can unload while the confirmation is open, and then
            // `setBlocked` returns without an error, so this must not stay silent.
            guard blockedUsers.isConfirmedBlocked(author, accountRef: accountRef) else {
                appState.present(.error(
                    L10n.string("Couldn't block user"),
                    message: blockedUsers.error ?? L10n.string("Please try again.")
                ))
                return
            }
            guard reporting else { return }
            await ModerationReportSender.sendBlockReport(
                reportedAccountIdHex: author,
                accountRef: accountRef,
                using: appState
            )
        }
    }

    private func canViewPollVotes(for record: AppMessageRecordFfi, viewModel: ConversationViewModel) -> Bool {
        viewModel.poll(for: record.messageIdHex) != nil && !viewModel.isDeleted(record.messageIdHex)
    }

    private func openPollVotes(for record: AppMessageRecordFfi, viewModel: ConversationViewModel) {
        guard let poll = viewModel.poll(for: record.messageIdHex) else { return }
        pollVotesTarget = PollVotesTarget(messageIdHex: record.messageIdHex, options: poll.options)
    }

    private func forwardingContext(for viewModel: ConversationViewModel) -> MediaForwardingContext {
        MediaForwardingContext(viewModel: viewModel) {
            if let forwardDestinationProvider { return try await forwardDestinationProvider() }
            return try await viewModel.forwardDestinations()
        }
    }

    private var currentVoicePlaybackScope: VoicePlaybackScope {
        VoicePlaybackScope(
            accountRef: appState.activeAccountRef,
            groupIdHex: viewModel?.group.groupIdHex ?? chat.groupIdHex,
            runtimeGeneration: appState.runtimeGeneration
        )
    }

    private func configureVoicePlayback() {
        let activeScope = currentVoicePlaybackScope
        voicePlayback.configure(
            scope: activeScope,
            currentScope: { currentVoicePlaybackScope },
            nextTarget: { completedKey in
                nextVoiceAutoplayTarget(after: completedKey)
            }
        )
    }

    private func reconcileVoicePlayback(in model: ConversationViewModel) {
        let present = Set(model.timeline.compactMap { row -> String? in
            guard case .message(let record, _) = row.kind,
                  !model.isDeleted(record.messageIdHex),
                  !model.timelineStore.isHidden(record.messageIdHex),
                  !model.timelineStore.isBlockedAuthor(record.sender)
            else { return nil }
            return record.messageIdHex
        })
        voicePlayback.reconcilePresentMessages(present)
    }

    private func revalidateActiveVoiceAttachment() async {
        let groupID = viewModel?.group.groupIdHex ?? chat.groupIdHex
        await voicePlayback.reconcileActiveAttachmentAvailability { [weak appState] attachment in
            guard let appState,
                  let account = appState.activeAccountRef,
                  let client = try? appState.currentMarmotClient() else {
                return false
            }
            let target: AttachmentLocalTargetFfi
            if let direct = attachment.localTarget {
                target = direct
            } else if let hint = attachment.sourceHint,
                      let resolved = try? await client.findAttachmentTarget(
                          accountRef: account,
                          groupID: groupID,
                          hint: hint
                      ) {
                target = resolved
            } else {
                return false
            }
            let assets = try? await client.marmot.attachmentLocalAssets(
                accountRef: account,
                groupIdHex: groupID,
                targets: [target]
            )
            return assets?.first?.reference != nil
        }
    }

    private func nextVoiceAutoplayTarget(after completed: VoicePlaybackItemKey) -> VoicePlaybackAutoplayTarget? {
        guard LockdownModeStore.shared.attachmentScope != .off, let model = viewModel else { return nil }
        var attachmentLookup: [VoicePlaybackItemKey: (item: MessageMediaAttachment, sender: String)] = [:]
        let rows: [VoiceAutoplayRow] = model.timeline.map { row in
            switch row.kind {
            case .systemEvent:
                return VoiceAutoplayRow(messageIdHex: row.id, kind: .skippable)
            case .message(let record, let status):
                let projected = VoiceNoteAutoplayPolicy.row(
                    for: record,
                    status: status,
                    isDeleted: model.isDeleted(record.messageIdHex),
                    isHidden: model.timelineStore.isHidden(record.messageIdHex),
                    isBlockedAuthor: model.timelineStore.isBlockedAuthor(record.sender),
                    mediaItems: model.mediaItems(for: row)
                )
                for audioItem in projected.eligibleAudio {
                    attachmentLookup[VoicePlaybackItemKey(messageIdHex: record.messageIdHex, attachmentID: audioItem.id)] =
                        (item: audioItem, sender: record.sender)
                }
                return projected.row
            }
        }
        guard let nextKey = VoiceNoteAutoplayPolicy.nextTarget(after: completed, in: rows),
              let nextEntry = attachmentLookup[nextKey]
        else { return nil }
        let viewerAccountIdHex = appState.activeAccount?.accountIdHex
        let isFromMe = viewerAccountIdHex.map {
            nextEntry.sender.caseInsensitiveCompare($0) == .orderedSame
        } ?? false
        let allowsAttachmentScope = LockdownModeStore.shared.allowsSender(
            scope: LockdownModeStore.shared.attachmentScope,
            senderAccountIdHex: nextEntry.sender,
            isFromMe: isFromMe,
            viewerAccountKey: viewerAccountIdHex
        )
        guard VoiceNoteAutoplayPolicy.allowsAutoplay(
            allowsAutomaticMediaLoads: model.allowsAutomaticMediaLoads,
            hasLocalData: nextEntry.item.localData != nil,
            allowsAttachmentScope: allowsAttachmentScope
        ) else { return nil }
        return VoicePlaybackAutoplayTarget(
            key: nextKey,
            item: nextEntry.item,
            loader: mediaLoader(for: model)
        )
    }

    private func openTranscriptMedia(_ target: TranscriptMediaTarget, rowID: String, in model: ConversationViewModel) {
        voicePlayback.stop()
        func currentRow() -> (row: TimelineItem, slots: [MessageMediaAttachment])? {
            guard target.scope.isCurrent(viewModel, appState: appState),
                  let row = model.timeline.first(where: { $0.id == rowID }), case .message(let record, _) = row.kind,
                  !model.isDeleted(record.messageIdHex), !model.timelineStore.isHidden(record.messageIdHex),
                  !model.timelineStore.isBlockedAuthor(record.sender) else { return nil }
            return (row, model.mediaItems(for: row).map { $0.transcriptItem(in: record.messageIdHex) })
        }
        guard let current = currentRow() else { return }
        if current.slots.contains(where: { $0.canUseBytesPrepared(for: target.item) }) {
            transcriptMedia = TranscriptMediaSession(target)
            return
        }
        // A tap can finish decoding after the outgoing attachment has been confirmed.
        guard let pending = target.pending,
              let gallery = model.transcriptMediaGallery(opening: target.id, initialData: nil) else { return }
        let intent = mediaOpenIntent.current
        Task {
            guard let confirmed = await gallery.confirmedSelection(for: pending), mediaOpenIntent.current == intent,
                  let updated = currentRow(), let visible = updated.slots.first(where: {
                      $0.canUseBytesPrepared(for: confirmed) && $0.localTarget == confirmed.localTarget
                  }) else { return }
            transcriptMedia = TranscriptMediaSession(.init(item: visible, scope: target.scope, initialData: pending.data,
                row: updated.row, media: updated.slots))
        }
    }

    private func mediaLoader(for viewModel: ConversationViewModel, documentRowID: String? = nil) -> ConversationMediaLoader {
        let opening = MessageBubble.MediaOpenScope(viewModel, appState: appState)
        return ConversationMediaLoader { media in
            try await viewModel.data(for: media)
        } playbackFileURL: { media in
            try await viewModel.playbackFileURL(for: media)
        } openHandoff: { media, control in
            try await viewModel.openHandoff(for: media, control: control)
        } canShareDocument: { media, leasedTarget in
            @MainActor func isPresented(requiringOwnBytes: Bool = false) -> Bool {
                guard opening.isCurrent(self.viewModel, appState: appState), let documentRowID,
                      let row = viewModel.timeline.first(where: { $0.id == documentRowID }),
                      case .message(let record, _) = row.kind, !viewModel.isDeleted(record.messageIdHex),
                      !viewModel.timelineStore.isHidden(record.messageIdHex), !viewModel.timelineStore.isBlockedAuthor(record.sender)
                else { return false }
                if requiringOwnBytes, record.direction != "sent" || media.localData == nil { return false }
                return viewModel.mediaItems(for: row).contains {
                    $0.isSameDocumentSource(as: media, leasedTarget: leasedTarget) && (!requiringOwnBytes || $0.localDataToken == media.localDataToken)
                }
            }
            // A confirmed own send can still have only the sender’s local copy.
            guard let target = leasedTarget else { return isPresented(requiringOwnBytes: true) }
            guard isPresented() else { return false }
            guard let scope = AttachmentHistoryPager.Scope(appState: appState, group: viewModel.group.groupIdHex) else { return false }
            return try await scope.stillRetains(target, in: appState) && isPresented()
        } admitAutomaticAttachment: { media in
            await viewModel.admitAutomaticAttachment(for: media)
        } verifiedKind: { media in
            viewModel.verifiedKind(for: media)
        }
    }

    private func actionsMenu(
        for record: AppMessageRecordFfi,
        status: MessageStatus,
        rowId: String? = nil,
        alignsTrailing: Bool,
        surfaceWidth: CGFloat,
        maximumActionHeight: CGFloat,
        onOpenGIF: (() -> Void)?,
        viewModel: ConversationViewModel
    ) -> MessageActionsMenu {
        let selectedReaction = viewModel.reactions(for: record.messageIdHex).first(where: \.mine)
        return MessageActionsMenu(
            phase: actionsPhase,
            canRetry: rowId.map {
                MessageRetryPresentation.isAvailable(
                    status: status,
                    hasRetryableSend: viewModel.canRetryFailedSend(rowId: $0)
                )
            } ?? false,
            canInteract: viewModel.offersSendActions,
            canCopy: MessagePreview.canCopyFromMessageMenu(record),
            canForward: MessageForwardingPolicy.forwardableText(for: record) != nil,
            canEdit: MessageEditingPolicy.canEdit(
                record,
                isDeleted: viewModel.isDeleted(record.messageIdHex),
                canSendMessages: viewModel.offersSendActions,
                myAccountId: viewModel.myAccountId
            ),
            canViewEditHistory: viewModel.hasEditHistory(record.messageIdHex),
            canDelete: viewModel.deleteCapability(for: record).canDelete,
            canReport: viewModel.canReport(record),
            canBlock: canBlockAuthor(of: record, viewModel: viewModel),
            canViewVotes: canViewPollVotes(for: record, viewModel: viewModel),
            onOpenGIF: onOpenGIF,
            speechActions: speechActions(for: record, in: viewModel),
            canTapTranscribe: speech.transcribingID != nil || (speech.checkedVoice.map { checked in
                guard let row = speechRow(record.messageIdHex, in: viewModel) else { return false }
                return checked.request == voiceAvailabilityRequest(for: row, in: viewModel)
            } ?? false),
            onSpeechAction: { performSpeechAction($0, for: record, in: viewModel) },
            quickReactions: appState.quickReactions,
            selectedReaction: selectedReaction?.emoji,
            selectedReactionMessageId: selectedReaction?.reactionMessageIdHex,
            alignsTrailing: alignsTrailing,
            surfaceWidth: surfaceWidth,
            maximumActionHeight: maximumActionHeight,
            onRetry: {
                guard let rowId else { return }
                dismissActions(resumingComposerFocus: true)
                Task { await viewModel.retryFailedSend(rowId: rowId) }
            },
            onReact: { emoji in
                Task { @MainActor in
                    guard actionsPhase == .presented, actionsTarget?.record.messageIdHex == record.messageIdHex else { return }
                    if queueReactionIfNotReady(emoji, on: record, status: status, viewModel: viewModel) {
                        dismissActions(resumingComposerFocus: true)
                        return
                    }
                    await handlePickedReaction(emoji, on: record, viewModel: viewModel) { details in
                        dismissActions(resumingComposerFocus: details == nil)
                        if let details { reactionDetailsTarget = details }
                    }
                }
            },
            onReply: {
                dismissActions()
                beginReply(to: record, viewModel: viewModel)
            },
            onCopy: {
                SensitiveClipboard.copyLocalOnly(viewModel.copyBody(of: record))
                Haptics.tap()
                dismissActions(resumingComposerFocus: true)
            },
            onForward: {
                let target = ActionsTarget(record: record, status: status)
                dismissActions()
                forwardTarget = target
            },
            onEdit: {
                dismissActions()
                beginEdit(record, viewModel: viewModel)
            },
            onViewEditHistory: {
                let target = ActionsTarget(record: record, status: status)
                dismissActions()
                editHistoryTarget = target
            },
            onInfo: {
                let target = ActionsTarget(record: record, status: status)
                dismissActions()
                messageInfoTarget = target
            },
            onSelect: {
                dismissActions()
                beginMessageSelection(with: record)
            },
            onDelete: {
                let target = ActionsTarget(record: record, status: status)
                dismissActions()
                deleteTarget = target
            },
            onMoreEmoji: {
                let target = record
                dismissActions()
                emojiPickerTarget = ActionsTarget(record: target, status: status)
            },
            onReport: {
                dismissActions()
                reportTarget = ActionsTarget(record: record, status: status)
            },
            onBlock: {
                dismissActions()
                if blockedUsers.canMutate {
                    pendingMessageActions.supersedeBlock()
                    blockTarget = ActionsTarget(record: record, status: status)
                } else {
                    pendingMessageActions.enqueue(
                        .block, messageIdHex: record.messageIdHex,
                        accountRef: appState.activeAccountRef,
                        payload: ActionsTarget(record: record, status: status)
                    )
                }
            },
            onViewVotes: {
                dismissActions()
                openPollVotes(for: record, viewModel: viewModel)
            }
        )
    }

}

/// Tracks only visibility edge changes so scrolling does not publish every
/// row's frame through SwiftUI preferences on each display refresh.
final class TimelineVisibilityStore {
    private(set) var visibleRowKeys: Set<String> = []

    @discardableResult
    func set(_ rowKey: String, isVisible: Bool) -> Bool {
        if isVisible {
            return visibleRowKeys.insert(rowKey).inserted
        }
        return visibleRowKeys.remove(rowKey) != nil
    }
}

// Only the positioning task needs to restart when the target is re-aimed.
@Observable
@MainActor
private final class TimelinePositionRequest {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    var generation = 0
}

private struct TimelinePositionTask: ViewModifier {
    let request: TimelinePositionRequest
    let action: @MainActor () async -> Void

    func body(content: Content) -> some View {
        content.task(id: request.generation) { await action() }
    }
}

private struct TimelineRowVisibilityModifier: ViewModifier {
    let rowKey: String
    let store: TimelineVisibilityStore
    let onBecameVisible: () -> Void
    var onBecameHidden: () -> Void = {}
    /// Every row-level visibility flip, including ones the shared store
    /// doesn't report (relative timestamps track their own rows).
    var onVisibilityChange: (Bool) -> Void = { _ in }

    // Only media views that read this object need a new body when visibility changes.
    @State private var visibility = TimelineRowVisibility()

    func body(content: Content) -> some View {
        content
            .environment(\.timelineRowVisibility, visibility)
            .onScrollVisibilityChange(
                threshold: TimelineViewportVisibility.minimumVisibleFraction
            ) { nextIsVisible in
                guard nextIsVisible != visibility.isVisible else { return }
                visibility.isVisible = nextIsVisible
                onVisibilityChange(nextIsVisible)
                guard store.set(rowKey, isVisible: nextIsVisible) else { return }
                if nextIsVisible {
                    onBecameVisible()
                } else {
                    onBecameHidden()
                }
            }
            // A lazy timeline can drop a row in a jump, before it is seen leaving.
            .onDisappear {
                guard visibility.isVisible else { return }
                visibility.isVisible = false
                onVisibilityChange(false)
                if store.set(rowKey, isVisible: false) { onBecameHidden() }
            }
    }
}

/// Keeps scroll-target visibility out of SwiftUI state invalidation. The
/// values are consumed only by the scroll callbacks that drive initial
/// positioning, so publishing each row-edge transition would needlessly
/// rebuild the whole conversation while the user drags.
final class TimelineTargetVisibilityStore {
    private(set) var visibleTargetIDs: Set<String> = []

    func replace(with visibleTargetIDs: Set<String>) {
        guard self.visibleTargetIDs != visibleTargetIDs else { return }
        self.visibleTargetIDs = visibleTargetIDs
    }
}

/// The latest overscroll past the bottom, read when the opening position
/// settles. Kept out of SwiftUI state for the same reason as target visibility.
final class TimelineOverscrollStore {
    var pastBottom: CGFloat = 0
}

/// Re-runs queued message actions when the readiness they wait for changes or an
/// overlay closes, and when the earliest deadline passes.
private struct PendingMessageActionResumer: ViewModifier {
    let canSend: Bool?
    let canMutate: Bool
    let accountRef: String?
    let overlayOpen: Bool
    let nextDeadline: Date?
    let onChange: () -> Void
    let onDeadline: () async -> Void

    func body(content: Content) -> some View {
        content
            .onChange(of: canSend) { _, _ in onChange() }
            .onChange(of: canMutate) { _, _ in onChange() }
            .onChange(of: accountRef) { _, _ in onChange() }
            .onChange(of: overlayOpen) { _, _ in onChange() }
            .task(id: nextDeadline) { await onDeadline() }
    }
}

private struct UnreadMessagesDivider: View {
    var body: some View {
        HStack(spacing: 10) {
            line
            Text("Unread")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tint)
            line
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .accessibilityElement(children: .combine)
    }

    private var line: some View {
        Rectangle()
            .fill(Color.accentColor.opacity(0.65))
            .frame(height: 1)
    }
}

struct RowFramePreference: Equatable {
    enum Part: Equatable { case row, bubble, body, document(LiftedDocumentDetails) }
    var part: Part = .row
    let key: String
    var frame: CGRect?
}

struct RowFramesKey: PreferenceKey {
    static let defaultValue: [RowFramePreference] = []
    static func reduce(value: inout [RowFramePreference], nextValue: () -> [RowFramePreference]) {
        value.append(contentsOf: nextValue())
    }
}

@MainActor
final class TimelineKeyboardDismissController: NSObject, UIGestureRecognizerDelegate {
    var onTap: () -> Void
    private(set) weak var installedScrollView: UIScrollView?

    lazy var recognizer: UITapGestureRecognizer = {
        let recognizer = UITapGestureRecognizer(
            target: self,
            action: #selector(handleRecognizedTap)
        )
        recognizer.cancelsTouchesInView = false
        recognizer.delaysTouchesBegan = false
        recognizer.delaysTouchesEnded = false
        recognizer.delegate = self
        return recognizer
    }()

    init(onTap: @escaping () -> Void) {
        self.onTap = onTap
    }

    func install(on scrollView: UIScrollView?) {
        guard installedScrollView !== scrollView else { return }
        installedScrollView?.removeGestureRecognizer(recognizer)
        installedScrollView = scrollView
        scrollView?.addGestureRecognizer(recognizer)
    }

    func uninstall() {
        install(on: nil)
    }

    @objc func handleRecognizedTap() {
        onTap()
    }

    func gestureRecognizer(
        _: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        !Self.isCompetingTimelineGesture(otherGestureRecognizer)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRequireFailureOf otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        gestureRecognizer === recognizer
            && Self.isCompetingTimelineGesture(otherGestureRecognizer)
    }

    private static func isCompetingTimelineGesture(_ recognizer: UIGestureRecognizer) -> Bool {
        recognizer is UIPanGestureRecognizer || recognizer is UILongPressGestureRecognizer
    }
}

private struct TimelineKeyboardDismissInstaller: UIViewRepresentable {
    let onTap: () -> Void

    func makeCoordinator() -> TimelineKeyboardDismissController {
        TimelineKeyboardDismissController(onTap: onTap)
    }

    func makeUIView(context: Context) -> TimelineKeyboardDismissAttachmentView {
        let view = TimelineKeyboardDismissAttachmentView()
        view.controller = context.coordinator
        return view
    }

    func updateUIView(_ uiView: TimelineKeyboardDismissAttachmentView, context: Context) {
        context.coordinator.onTap = onTap
        uiView.controller = context.coordinator
        uiView.resolveScrollView()
    }

    static func dismantleUIView(
        _ uiView: TimelineKeyboardDismissAttachmentView,
        coordinator: TimelineKeyboardDismissController
    ) {
        uiView.controller = nil
        coordinator.uninstall()
    }
}

final class TimelineKeyboardDismissAttachmentView: UIView {
    weak var controller: TimelineKeyboardDismissController?

    override func didMoveToSuperview() {
        super.didMoveToSuperview()
        resolveScrollView()
    }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        resolveScrollView()
        DispatchQueue.main.async { [weak self] in
            self?.resolveScrollView()
        }
    }

    func resolveScrollView() {
        controller?.install(on: enclosingScrollView())
    }

    private func enclosingScrollView() -> UIScrollView? {
        var candidate = superview
        while let view = candidate {
            if let scrollView = view as? UIScrollView {
                return scrollView
            }
            candidate = view.superview
        }
        return nil
    }
}

private struct ConversationTimelineContent<Content: View>: View {
    let viewModel: ConversationViewModel?
    let content: () -> Content
    let onProjectionChange: (ConversationViewModel) -> Void

    var body: some View {
        content()
            .onChange(of: viewModel?.timelineProjectionGeneration) {
                if let viewModel { onProjectionChange(viewModel) }
            }
    }
}
