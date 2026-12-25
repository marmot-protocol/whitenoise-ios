import Testing
import Foundation
import SwiftUI
import UIKit
import AVFoundation
import Combine
import Synchronization
@testable import whitenoise_ios
@testable import MarmotKit

struct MessageMediaGridPresentationTests {

    @Test func onlyThreeAcrossVideoTilesOmitTheirDuration() {
        // The three-item layout also has 84-point tiles, stacked beside a larger one.
        for count in 1...4 {
            let layout = MessageMediaGridPresentation.layout(totalCount: count, maxWidth: 256)
            #expect(layout.threeAcrossTiles.isEmpty)
        }
        for count in [5, 6] {
            let layout = MessageMediaGridPresentation.layout(totalCount: count, maxWidth: 256)
            #expect(layout.threeAcrossTiles == 2..<5)
        }
    }

    @Test func gridShowsAtMostFiveTilesAndCountsHiddenAttachments() {
        #expect(MessageMediaGridPresentation.visibleCount(totalCount: 1) == 1)
        #expect(MessageMediaGridPresentation.visibleCount(totalCount: 4) == 4)
        #expect(MessageMediaGridPresentation.visibleCount(totalCount: 6) == 5)
        #expect(MessageMediaGridPresentation.hiddenCount(totalCount: 4) == 0)
        #expect(MessageMediaGridPresentation.hiddenCount(totalCount: 6) == 1)
    }

    @Test func galleryCompositionMatchesDesignedTwoThreeAndFiveItemFrames() {
        let two = MessageMediaGridPresentation.layout(totalCount: 2, maxWidth: 256)
        #expect(two.size == CGSize(width: 256, height: 127))
        #expect(two.frames == [
            CGRect(x: 0, y: 0, width: 127, height: 127),
            CGRect(x: 129, y: 0, width: 127, height: 127),
        ])

        let three = MessageMediaGridPresentation.layout(totalCount: 3, maxWidth: 256)
        #expect(three.size == CGSize(width: 256, height: 170))
        #expect(three.frames == [
            CGRect(x: 0, y: 0, width: 170, height: 170),
            CGRect(x: 172, y: 0, width: 84, height: 84),
            CGRect(x: 172, y: 86, width: 84, height: 84),
        ])

        let overflow = MessageMediaGridPresentation.layout(totalCount: 7, maxWidth: 256)
        #expect(overflow.size == CGSize(width: 256, height: 213))
        #expect(overflow.frames.count == 5)
        #expect(overflow.overflowCount == 2)
    }

    @Test func galleryCompositionScalesToTheAvailableBubbleWidth() {
        let layout = MessageMediaGridPresentation.layout(totalCount: 2, maxWidth: 128)
        #expect(layout.size == CGSize(width: 128, height: 63.5))
        #expect(layout.frames[0] == CGRect(x: 0, y: 0, width: 63.5, height: 63.5))
        #expect(layout.frames[1] == CGRect(x: 64.5, y: 0, width: 63.5, height: 63.5))
    }
}
