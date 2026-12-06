import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
@Suite
struct ComposerTextInputLayoutTests {
    private struct Harness: View {
        @State private var text = ""
        @State private var focused = false
        var body: some View {
            ComposerTextInput(text: $text, isFocused: $focused, fontSize: 18, focusRequest: 0, onPasteImage: { _ in })
                .frame(width: 240)
        }
    }

    private func input(in view: UIView) -> ImagePasteTextView? {
        if let input = view as? ImagePasteTextView { return input }
        return view.subviews.lazy.compactMap { input(in: $0) }.first
    }

    @Test func hostedComposerScrollsToCaretAfterGrowingPastHeightLimit() async throws {
        let controller = UIHostingController(rootView: Harness())
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }
        controller.view.frame = window.bounds
        controller.view.layoutIfNeeded()
        let textView = try #require(input(in: controller.view))
        for index in 1...10 {
            textView.insertText("Line \(index)\n")
            await Task.yield()
            controller.view.setNeedsLayout()
            controller.view.layoutIfNeeded()
            textView.layoutIfNeeded()
        }
        #expect(textView.bounds.height <= 112)
        #expect(textView.isScrollEnabled)
        #expect(textView.contentSize.height > textView.bounds.height)
        let caret = textView.caretRect(for: textView.endOfDocument)
        #expect(caret.maxY <= textView.bounds.maxY + 1)
        #expect(textView.contentOffset.y > 0)
        // Scrolling through older draft text must not snap back on a layout pass.
        textView.setContentOffset(.zero, animated: false)
        textView.setNeedsLayout()
        textView.layoutIfNeeded()
        #expect(textView.contentOffset.y == 0)
        #expect(textView.isScrollEnabled)

        // Moving the insertion point requests a reveal without rewriting the draft.
        let original = textView.text
        textView.selectedRange = NSRange(location: (textView.text as NSString).length, length: 0)
        textView.delegate?.textViewDidChangeSelection?(textView)
        textView.layoutIfNeeded()
        #expect(textView.contentOffset.y > 0)
        #expect(textView.text == original)

        textView.selectedRange = NSRange(location: 0, length: (textView.text as NSString).length)
        textView.insertText("Short again")
        await Task.yield()
        controller.view.setNeedsLayout()
        controller.view.layoutIfNeeded()
        textView.layoutIfNeeded()
        #expect(!textView.isScrollEnabled)
        #expect(textView.bounds.height < 112)
        #expect(textView.contentOffset.y == 0)
    }

    @Test func remountedComposerDoesNotReplayFocusWhenFocusRequestIsReset() async throws {
        struct RemountHarness: View {
            @State private var text = ""
            @Binding var focused: Bool
            let focusRequest: Int
            var body: some View {
                ComposerTextInput(
                    text: $text,
                    isFocused: $focused,
                    fontSize: 18,
                    focusRequest: focusRequest,
                    onPasteImage: { _ in }
                )
                .frame(width: 240)
            }
        }

        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )
        let previousKeyWindow = scene.keyWindow
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        defer { window.isHidden = true; window.rootViewController = nil; previousKeyWindow?.makeKey() }

        // A freshly mounted composer with focusRequest == 0 must stay unfocused.
        var focusedAfterReset = false
        let resetHost = UIHostingController(rootView: RemountHarness(
            focused: Binding(get: { focusedAfterReset }, set: { focusedAfterReset = $0 }),
            focusRequest: 0
        ))
        window.rootViewController = resetHost
        window.makeKeyAndVisible()
        resetHost.view.layoutIfNeeded()
        await Task.yield()
        let resetTextView = try #require(input(in: resetHost.view))
        #expect(!resetTextView.isFirstResponder)
        #expect(!focusedAfterReset)

        // A freshly mounted composer with a positive focusRequest restores focus.
        var focusedAfterRestore = false
        let restoreHost = UIHostingController(rootView: RemountHarness(
            focused: Binding(get: { focusedAfterRestore }, set: { focusedAfterRestore = $0 }),
            focusRequest: 1
        ))
        window.rootViewController = restoreHost
        restoreHost.view.layoutIfNeeded()
        let restoreTextView = try #require(input(in: restoreHost.view))
        try await eventually { restoreTextView.isFirstResponder || focusedAfterRestore }
        #expect(restoreTextView.isFirstResponder || focusedAfterRestore)
    }
}
