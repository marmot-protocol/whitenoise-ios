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
    }

    @Test func accessibilityActionDistinguishesAddRemoveAndMultiReactionDetails() {
        let thumbsOnlyMine = [
            ConversationViewModel.ReactionTally(emoji: "👍", count: 1, mine: true)
        ]
        let thumbsAndFireMine = [
            ConversationViewModel.ReactionTally(emoji: "👍", count: 1, mine: true),
            ConversationViewModel.ReactionTally(emoji: "🔥", count: 1, mine: true),
        ]
        let thumbsOthersOnly = [
            ConversationViewModel.ReactionTally(emoji: "👍", count: 2, mine: false)
        ]

        #expect(DoubleTapReactionPolicy.accessibilityAction(
            for: "👍", reactions: [], omittedKinds: 0
        ) == .add)
        #expect(DoubleTapReactionPolicy.accessibilityAction(
            for: "👍", reactions: thumbsOthersOnly, omittedKinds: 0
        ) == .add)
        #expect(DoubleTapReactionPolicy.accessibilityAction(
            for: "👍", reactions: thumbsOnlyMine, omittedKinds: 0
        ) == .remove)
        #expect(DoubleTapReactionPolicy.accessibilityAction(
            for: "👍", reactions: thumbsAndFireMine, omittedKinds: 0
        ) == .showDetails)
        #expect(DoubleTapReactionPolicy.accessibilityAction(
            for: "👍", reactions: thumbsOnlyMine, omittedKinds: 1
        ) == .showDetails)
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

        // Must never recognize simultaneously with child tap recognizers, pans,
        // or long presses so SwiftUI buttons and links keep priority.
        #expect(!MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: pan))
        #expect(!MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: holdOnBubble))
        #expect(!MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: childSingleTap))
        #expect(!MessageDoubleTapGesturePolicy.shouldRecognizeSimultaneously(with: scrollSingleTap))
    }

    @Test func doubleTapCoordinatorDoesNotRecognizeSimultaneouslyWithChildTapsWhileCoexistingWithKeyboardDismiss() {
        let scrollView = UIScrollView()
        let bubble = UIView()
        let child = UIView()
        bubble.addSubview(child)
        scrollView.addSubview(bubble)

        let coordinator = MessageDoubleTapGesture.Coordinator(onDoubleTap: {})
        let doubleTap = MessageDoubleTapGesture.configuredRecognizer(delegate: coordinator, isEnabled: true)
        bubble.addGestureRecognizer(doubleTap)

        let childTap = UITapGestureRecognizer()
        childTap.numberOfTapsRequired = 1
        child.addGestureRecognizer(childTap)

        let keyboardDismiss = TimelineKeyboardDismissController(onTap: {})
        keyboardDismiss.install(on: scrollView)

        #expect(doubleTap.numberOfTapsRequired == 2)
        #expect(doubleTap.numberOfTouchesRequired == 1)
        #expect(!doubleTap.cancelsTouchesInView)
        #expect(!doubleTap.delaysTouchesBegan)
        #expect(!doubleTap.delaysTouchesEnded)

        // Child single-tap gestures keep priority; double-tap must not fire alongside them.
        #expect(!coordinator.gestureRecognizer(doubleTap, shouldRecognizeSimultaneouslyWith: childTap))
        // Keyboard-dismiss tap on the scroll view coexists via its own delegate
        // without failing tap 1 of the double-tap.
        #expect(!coordinator.gestureRecognizer(doubleTap, shouldRequireFailureOf: keyboardDismiss.recognizer))
        #expect(keyboardDismiss.gestureRecognizer(keyboardDismiss.recognizer, shouldRecognizeSimultaneouslyWith: doubleTap))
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
