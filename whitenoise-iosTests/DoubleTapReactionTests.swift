import Foundation
import Observation
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
struct DoubleTapReactionTests {
    @Test func defaultReactionFallsBackToThumbsUpForInvalidValues() {
        #expect(DoubleTapReaction.defaultEmoji == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: nil) == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: "") == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: "   \n") == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: "\u{202E}") == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: "hello") == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: ":marmot:") == "👍")
        #expect(DoubleTapReaction.resolved(rawValue: "👍🔥") == "👍")

        #expect(DoubleTapReaction.resolved(rawValue: "❤️") == "❤️")
        #expect(DoubleTapReaction.resolved(rawValue: "🔥") == "🔥")
        #expect(DoubleTapReaction.resolved(rawValue: "👨‍👩‍👧") == "👨‍👩‍👧")
        #expect(DoubleTapReaction.resolved(rawValue: "  \u{202E}🎉\u{200B} ") == "🎉")
    }

    @Test func appearanceStorePersistsPublishesAndResetsDoubleTapReaction() throws {
        let suiteName = "double-tap-reaction-tests.\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = AppAppearanceStore(defaults: defaults, themeApplier: { _ in })
        #expect(store.doubleTapReaction == "👍")

        let observation = DoubleTapObservationProbe()
        withObservationTracking {
            _ = store.doubleTapReaction
        } onChange: {
            observation.recordChange()
        }

        store.setDoubleTapReaction("🔥")

        #expect(observation.changeCount == 1)
        #expect(store.doubleTapReaction == "🔥")
        #expect(defaults.string(forKey: DoubleTapReaction.storageKey) == "🔥")

        let reopened = AppAppearanceStore(defaults: defaults, themeApplier: { _ in })
        #expect(reopened.doubleTapReaction == "🔥")

        // Custom shortcodes and non-emoji fall back to thumbs-up.
        store.setDoubleTapReaction(":marmot:")
        #expect(store.doubleTapReaction == "👍")

        // Erasure wipes stored preferences before the live store resets.
        store.setDoubleTapReaction("😂")
        defaults.removePersistentDomain(forName: suiteName)
        store.resetToDefaults()
        #expect(store.doubleTapReaction == "👍")

        store.setDoubleTapReaction("🎉")
        #expect(defaults.string(forKey: DoubleTapReaction.storageKey) == "🎉")
    }

    @Test func doubleTapPolicyAllowsOnlyInteractiveConfirmedMessages() {
        #expect(DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: false
        ))
        #expect(DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .sent,
            isDeleted: false
        ))

        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: false,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: false
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: true,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: false
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: false,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: false
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "",
            status: .received,
            isDeleted: false
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .sending,
            isDeleted: false
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .failed,
            isDeleted: false
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: true
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: false,
            displaysReader: true
        ))
        #expect(!DoubleTapReactionPolicy.canReact(
            interactionsEnabled: true,
            isNavigating: false,
            offersSendActions: true,
            messageIdHex: "abcd1234",
            status: .received,
            isDeleted: false,
            usesReviewLayout: true
        ))
    }

    @Test func doubleTapGesturePolicyArbitratesControlsAndCompetingRecognizers() {
        let scrollView = UIScrollView()
        let bubble = UIView()
        let label = UILabel()
        let button = UIButton()
        let buttonInner = UIView()
        let slider = UISlider()
        let textView = UITextView()
        button.addSubview(buttonInner)
        bubble.addSubview(label)
        bubble.addSubview(button)
        bubble.addSubview(slider)
        bubble.addSubview(textView)
        scrollView.addSubview(bubble)

        #expect(!MessageDoubleTapGesturePolicy.ignoresTouch(in: bubble, stoppingAt: bubble))
        #expect(!MessageDoubleTapGesturePolicy.ignoresTouch(in: label, stoppingAt: bubble))
        #expect(MessageDoubleTapGesturePolicy.ignoresTouch(in: button, stoppingAt: bubble))
        #expect(MessageDoubleTapGesturePolicy.ignoresTouch(in: buttonInner, stoppingAt: bubble))
        #expect(MessageDoubleTapGesturePolicy.ignoresTouch(in: slider, stoppingAt: bubble))
        #expect(MessageDoubleTapGesturePolicy.ignoresTouch(in: textView, stoppingAt: bubble))

        let holdOnBubble = UILongPressGestureRecognizer()
        bubble.addGestureRecognizer(holdOnBubble)
        let holdOnChild = UILongPressGestureRecognizer()
        label.addGestureRecognizer(holdOnChild)
        let childSingleTap = UITapGestureRecognizer()
        childSingleTap.numberOfTapsRequired = 1
        label.addGestureRecognizer(childSingleTap)
        let scrollSingleTap = UITapGestureRecognizer()
        scrollSingleTap.numberOfTapsRequired = 1
        scrollView.addGestureRecognizer(scrollSingleTap)
        let pan = UIPanGestureRecognizer()
        scrollView.addGestureRecognizer(pan)

        #expect(MessageDoubleTapGesturePolicy.shouldRequireFailure(of: holdOnBubble, recognizerView: bubble))
        #expect(MessageDoubleTapGesturePolicy.shouldRequireFailure(of: holdOnChild, recognizerView: bubble))
        // Do not require failure of single-tap recognizers like the timeline
        // keyboard-dismiss recognizer on the scroll view.
        #expect(!MessageDoubleTapGesturePolicy.shouldRequireFailure(of: childSingleTap, recognizerView: bubble))
        #expect(!MessageDoubleTapGesturePolicy.shouldRequireFailure(of: scrollSingleTap, recognizerView: bubble))
        #expect(!MessageDoubleTapGesturePolicy.shouldRequireFailure(of: pan, recognizerView: bubble))

        #expect(!MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: pan))
        #expect(!MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: holdOnBubble))
        #expect(MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: scrollSingleTap))
    }
}

private final class DoubleTapObservationProbe: Sendable {
    private let changes = Mutex(0)

    var changeCount: Int {
        changes.withLock { $0 }
    }

    func recordChange() {
        changes.withLock { $0 += 1 }
    }
}
