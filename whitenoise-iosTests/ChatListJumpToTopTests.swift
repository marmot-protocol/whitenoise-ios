import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

struct ChatListJumpToTopTests {
    @Test func visibilityFollowsShowAtFiveAndHideAtTwoHysteresis() {
        // Starts hidden at the top and stays hidden through the dead band when scrolling down.
        var visible = false
        for index in 0..<5 {
            visible = ChatListJumpToTopPresentation.isVisible(
                previous: visible,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 30
            )
            #expect(!visible, "Expected hidden while descending at index \(index)")
        }

        // Crosses the show threshold at index 5.
        visible = ChatListJumpToTopPresentation.isVisible(
            previous: visible,
            firstVisibleIndex: 5,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 30
        )
        #expect(visible)

        // Remains visible inside the dead band (indices 4 and 3) when scrolling back up.
        for index in [4, 3] {
            visible = ChatListJumpToTopPresentation.isVisible(
                previous: visible,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 30
            )
            #expect(visible, "Expected sticky visibility in dead band at index \(index)")
        }

        // Hides once back within the first two rows (index <= 2).
        visible = ChatListJumpToTopPresentation.isVisible(
            previous: visible,
            firstVisibleIndex: 2,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 30
        )
        #expect(!visible)

        // Remains hidden if nudging back into the dead band from the top.
        for index in [3, 4] {
            visible = ChatListJumpToTopPresentation.isVisible(
                previous: visible,
                firstVisibleIndex: index,
                hasMoreBefore: false,
                selectionActive: false,
                rowCount: 30
            )
            #expect(!visible, "Expected hidden when nudging into dead band from top at index \(index)")
        }
    }

    @Test func windowedListWithEarlierPagesShowsControlEvenAtLocalRowZero() {
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: 0,
            hasMoreBefore: true,
            selectionActive: false,
            rowCount: 25
        ))
        #expect(ChatListJumpToTopPresentation.isVisible(
            previous: false,
            firstVisibleIndex: nil,
            hasMoreBefore: true,
            selectionActive: false,
            rowCount: 25
        ))
    }

    @Test func selectionModeAndEmptyListAlwaysSuppressControl() {
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: 20,
            hasMoreBefore: true,
            selectionActive: true,
            rowCount: 50
        ))
        #expect(!ChatListJumpToTopPresentation.isVisible(
            previous: true,
            firstVisibleIndex: 10,
            hasMoreBefore: false,
            selectionActive: false,
            rowCount: 0
        ))
    }

    @Test func actionTargetsRealWindowTopOrShortDeepScrollSnapAndHonorsReduceMotion() {
        // Window paged past the top must ask MDK to return the window to top.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 1,
            hasMoreBefore: true,
            rowCount: 50,
            reduceMotion: false
        ) == .returnWindowToTop)

        // Deep local scroll snaps to index 10 before animating to row 0.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 25,
            hasMoreBefore: false,
            rowCount: 50,
            reduceMotion: false
        ) == .scrollToTop(snapIndex: ChatListJumpToTopPresentation.snapBeforeAnimateIndex, animated: true))

        // Shallow scroll animates directly without snapping.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 8,
            hasMoreBefore: false,
            rowCount: 50,
            reduceMotion: false
        ) == .scrollToTop(snapIndex: nil, animated: true))

        // Reduce Motion jumps straight to top without animation or intermediate snap.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: 25,
            hasMoreBefore: false,
            rowCount: 50,
            reduceMotion: true
        ) == .scrollToTop(snapIndex: nil, animated: false))

        // Empty list produces no action.
        #expect(ChatListJumpToTopPresentation.action(
            firstVisibleIndex: nil,
            hasMoreBefore: false,
            rowCount: 0,
            reduceMotion: false
        ) == .none)
    }

    @Test func firstVisibleIndexResolvesAnchorAcrossDisplayOrder() {
        let ids = ["pinned-1", "pinned-2", "chat-3", "chat-4", "chat-5", "chat-6"]
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: "pinned-1", in: ids) == 0)
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: "chat-6", in: ids) == 5)
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: "missing", in: ids) == nil)
        #expect(ChatListJumpToTopPresentation.firstVisibleIndex(anchorID: nil, in: ids) == nil)
    }

    @MainActor @Test func jumpToTopButtonMeetsTapTargetAndRespectsDynamicTypeAndRTL() async throws {
        for (size, direction) in [
            (DynamicTypeSize.large, LayoutDirection.leftToRight),
            (DynamicTypeSize.accessibility5, LayoutDirection.leftToRight),
            (DynamicTypeSize.large, LayoutDirection.rightToLeft)
        ] {
            var tapped = false
            var buttonFrame = CGRect.zero
            let host = UIHostingController(rootView:
                ZStack {
                    Color.clear
                }
                .frame(width: 390, height: 600)
                .overlay(alignment: .bottomTrailing) {
                    WNIconButton(title: "Scroll to top", systemImage: "arrow.up") {
                        tapped = true
                    }
                    .accessibilityLabel(L10n.string("Scroll to top"))
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { buttonFrame = $0 }
                    .padding(.trailing, 16)
                    .padding(.bottom, 12)
                }
                .environment(\.dynamicTypeSize, size)
                .environment(\.layoutDirection, direction)
            )
            try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 390, height: 600)) { window in
                try await settleLayout(window) { buttonFrame.width > 0 && buttonFrame.height > 0 }
                // Accessible 44pt+ tap target (including at AX5 without unbounded explosion).
                #expect(buttonFrame.width >= 44)
                #expect(buttonFrame.height >= 44)
                #expect(buttonFrame.width <= 80)
                #expect(buttonFrame.minX >= 0 && buttonFrame.maxX <= 390)
                if direction == .leftToRight {
                    #expect(buttonFrame.midX > 200)
                } else {
                    #expect(buttonFrame.midX < 190)
                }
                #expect(!tapped)
            }
        }
    }
}
