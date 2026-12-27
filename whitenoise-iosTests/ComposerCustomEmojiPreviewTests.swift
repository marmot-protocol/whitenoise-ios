import MarmotKit
import SwiftUI
import Testing
import UIKit
@testable import whitenoise_ios

@MainActor
@Suite
struct ComposerCustomEmojiPreviewTests {
    private func makeTestImage(color: UIColor = .systemOrange) -> UIImage {
        UIGraphicsImageRenderer(size: CGSize(width: 20, height: 20)).image { context in
            color.setFill()
            context.cgContext.fillEllipse(in: CGRect(x: 0, y: 0, width: 20, height: 20))
        }
    }

    private func findTextView(in view: UIView) -> ImagePasteTextView? {
        if let input = view as? ImagePasteTextView { return input }
        return view.subviews.lazy.compactMap { findTextView(in: $0) }.first
    }

    @Test func attributedStringReplacesOnlyResolvedShortcodesAndRoundTrips() throws {
        let angry = try #require(CustomEmojiShortcode("marmot_angry"))
        let wave = try #require(CustomEmojiShortcode("marmot_wave"))
        let image = makeTestImage()
        let font = UIFont.systemFont(ofSize: 17)
        let draft = ":marmot_angry: Hey :unknown: :marmot_wave:!"

        let attributed = CustomEmojiComposerAttributedText.attributedString(
            for: draft,
            images: [angry: image],
            font: font
        )

        #expect(CustomEmojiComposerAttributedText.plainText(from: attributed) == draft)
        #expect(CustomEmojiComposerAttributedText.containsCustomEmojiAttachment(in: attributed))
        // :marmot_angry: -> 1 char attachment; " Hey :unknown: :marmot_wave:!" -> 29 chars
        #expect(attributed.length == 30)
        #expect(attributed.attribute(.attachment, at: 0, effectiveRange: nil) is CustomEmojiTextAttachment)
        #expect(
            CustomEmojiComposerAttributedText.matches(
                attributedText: attributed,
                draft: draft,
                images: [angry: image],
                font: font
            )
        )
        // Newly loaded image for :marmot_wave: invalidates the match so the composer upgrades it.
        #expect(
            !CustomEmojiComposerAttributedText.matches(
                attributedText: attributed,
                draft: draft,
                images: [angry: image, wave: image],
                font: font
            )
        )
        // Font size change invalidates the match so attachment bounds rescale.
        #expect(
            !CustomEmojiComposerAttributedText.matches(
                attributedText: attributed,
                draft: draft,
                images: [angry: image],
                font: UIFont.systemFont(ofSize: 24)
            )
        )
    }

    @Test func utf16RangeMappingTranslatesBetweenDisplayAndDraft() throws {
        let angry = try #require(CustomEmojiShortcode("marmot_angry"))
        let image = makeTestImage()
        let font = UIFont.systemFont(ofSize: 17)
        let draft = "Hi :marmot_angry: 😀!"

        let attributed = CustomEmojiComposerAttributedText.attributedString(
            for: draft,
            images: [angry: image],
            font: font
        )
        // Display: "Hi " (3) + attachment (1) + " 😀!" (4, since 😀 is 2 UTF-16 units) = 8
        #expect(attributed.length == 8)
        // Draft: "Hi " (3) + ":marmot_angry:" (14) + " 😀!" (4) = 21
        #expect((draft as NSString).length == 21)

        #expect(
            CustomEmojiComposerAttributedText.draftRange(
                fromDisplayRange: NSRange(location: 4, length: 4),
                in: attributed
            ) == NSRange(location: 17, length: 4)
        )
        #expect(
            CustomEmojiComposerAttributedText.displayRange(
                fromDraftRange: NSRange(location: 17, length: 4),
                in: attributed
            ) == NSRange(location: 4, length: 4)
        )
        // A draft offset inside :marmot_angry: snaps just after the attachment in display coordinates.
        #expect(
            CustomEmojiComposerAttributedText.displayLocation(fromDraftLocation: 8, in: attributed) == 4
        )
    }

    @Test func hostedComposerRendersAttachmentPreservesDraftAndCopiesShortcode() async throws {
        let angry = try #require(CustomEmojiShortcode("marmot_angry"))
        let image = makeTestImage()

        final class BindingBox {
            var text = ":marmot_angry:"
            var focused = false
        }
        let box = BindingBox()
        let textBinding = Binding(get: { box.text }, set: { box.text = $0 })
        let focusedBinding = Binding(get: { box.focused }, set: { box.focused = $0 })

        let makeRoot = {
            ComposerTextInput(
                text: textBinding,
                isFocused: focusedBinding,
                fontSize: 17,
                focusRequest: 0,
                customEmojiImages: [angry: image],
                onPasteImage: { _ in }
            )
            .frame(width: 260)
        }

        let controller = UIHostingController(rootView: makeRoot())
        try await withHostedWindow(
            controller,
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            awaitingFirstUpdate: false
        ) { _ in
            let textView = try #require(findTextView(in: controller.view))
            #expect(textView.attributedText.length == 1)
            #expect(textView.attributedText.attribute(.attachment, at: 0, effectiveRange: nil) is CustomEmojiTextAttachment)
            #expect(textView.selectedRange == NSRange(location: 1, length: 0))

            textView.insertText(" Hey")
            await Task.yield()
            #expect(box.text == ":marmot_angry: Hey")
            #expect(textView.typingAttributes[.attachment] == nil)

            // Selecting across the attachment copies the literal :shortcode: text rather than U+FFFC.
            textView.selectedRange = NSRange(location: 0, length: textView.attributedText.length)
            #expect(textView.selectedCustomEmojiPlainText() == ":marmot_angry: Hey")

            // Cutting a mixed selection updates both the injected pasteboard and the bound draft string.
            let pasteboard = UIPasteboard.withUniqueName()
            defer { UIPasteboard.remove(withName: pasteboard.name) }
            textView.selectedRange = NSRange(location: 0, length: 2)
            textView.performCut(to: pasteboard) {}
            await Task.yield()
            #expect(pasteboard.string == ":marmot_angry: ")
            #expect(box.text == "Hey")

            // Nonempty selection ending at the end of text is preserved when fontSize changes.
            box.text = ":marmot_angry: Hey"
            controller.rootView = ComposerTextInput(
                text: textBinding,
                isFocused: focusedBinding,
                fontSize: 17,
                focusRequest: 0,
                customEmojiImages: [angry: image],
                onPasteImage: { _ in }
            )
            .frame(width: 260)
            controller.view.layoutIfNeeded()
            textView.selectedRange = NSRange(location: 1, length: 4)
            controller.rootView = ComposerTextInput(
                text: textBinding,
                isFocused: focusedBinding,
                fontSize: 24,
                focusRequest: 0,
                customEmojiImages: [angry: image],
                onPasteImage: { _ in }
            )
            .frame(width: 260)
            controller.view.layoutIfNeeded()
            #expect(textView.font?.pointSize == 24)
            #expect(textView.selectedRange == NSRange(location: 1, length: 4))
            let resizedAttachment = textView.attributedText.attribute(.attachment, at: 0, effectiveRange: nil) as? CustomEmojiTextAttachment
            #expect(resizedAttachment?.bounds.width == CustomEmojiTextAttachment.side(for: UIFont.systemFont(ofSize: 24)))

            // Verify backspace at the end of an attachment removes the whole token.
            textView.selectedRange = NSRange(location: 1, length: 0)
            textView.deleteBackward()
            await Task.yield()
            #expect(box.text == " Hey")
        }
    }

    @Test func inPlaceTextStorageUpdateResolvesAndRescalesWithoutRebuilding() throws {
        let angry = try #require(CustomEmojiShortcode("marmot_angry"))
        let image = makeTestImage()
        let storage = NSTextStorage(
            string: "Hi :marmot_angry:!",
            attributes: CustomEmojiComposerAttributedText.baseAttributes(font: UIFont.systemFont(ofSize: 17))
        )

        CustomEmojiComposerAttributedText.applyInlineAttachments(
            to: storage,
            images: [angry: image],
            font: UIFont.systemFont(ofSize: 17)
        )
        #expect(CustomEmojiComposerAttributedText.plainText(from: storage) == "Hi :marmot_angry:!")
        #expect(storage.length == 5)
        #expect(storage.attribute(.attachment, at: 3, effectiveRange: nil) is CustomEmojiTextAttachment)

        CustomEmojiComposerAttributedText.applyInlineAttachments(
            to: storage,
            images: [angry: image],
            font: UIFont.systemFont(ofSize: 24)
        )
        let rescaled = storage.attribute(.attachment, at: 3, effectiveRange: nil) as? CustomEmojiTextAttachment
        #expect(rescaled?.bounds.width == CustomEmojiTextAttachment.side(for: UIFont.systemFont(ofSize: 24)))
    }

    @Test func containsShortcodeCandidateIgnoresOrdinaryColons() {
        #expect(!CustomEmojiText.containsShortcodeCandidate(in: ""))
        #expect(!CustomEmojiText.containsShortcodeCandidate(in: "10:30"))
        #expect(!CustomEmojiText.containsShortcodeCandidate(in: "https://example.com/a:b"))
        #expect(!CustomEmojiText.containsShortcodeCandidate(in: "Note: hello world"))
        #expect(CustomEmojiText.containsShortcodeCandidate(in: ":marmot_angry:"))
        #expect(CustomEmojiText.containsShortcodeCandidate(in: "Hi :party:!"))
    }

    @Test func externalDraftChangeDuringIMEUnmarksAndSyncsAndSelectionReconciles() async throws {
        let angry = try #require(CustomEmojiShortcode("marmot_angry"))
        let image = makeTestImage()

        final class BindingBox {
            var text = ""
            var focused = false
        }
        let box = BindingBox()
        let textBinding = Binding(get: { box.text }, set: { box.text = $0 })
        let focusedBinding = Binding(get: { box.focused }, set: { box.focused = $0 })

        let makeRoot = {
            ComposerTextInput(
                text: textBinding,
                isFocused: focusedBinding,
                fontSize: 17,
                focusRequest: 0,
                customEmojiImages: [angry: image],
                onPasteImage: { _ in }
            )
            .frame(width: 260)
        }

        let controller = UIHostingController(rootView: makeRoot())
        try await withHostedWindow(
            controller,
            frame: CGRect(x: 0, y: 0, width: 390, height: 844),
            awaitingFirstUpdate: false
        ) { _ in
            let textView = try #require(findTextView(in: controller.view))

            // Simulate active IME marked text, then an external draft clear (e.g. Send).
            textView.setMarkedText("nihao", selectedRange: NSRange(location: 5, length: 0))
            #expect(textView.markedTextRange != nil)
            box.text = ""
            controller.rootView = makeRoot()
            controller.view.layoutIfNeeded()
            #expect(textView.markedTextRange == nil)
            #expect(textView.text == "")

            // Simulate IME confirming :marmot_angry: where selection callback runs after unmarkText.
            textView.textStorage.replaceCharacters(
                in: NSRange(location: 0, length: textView.textStorage.length),
                with: NSAttributedString(
                    string: ":marmot_angry:",
                    attributes: CustomEmojiComposerAttributedText.baseAttributes(font: UIFont.systemFont(ofSize: 17))
                )
            )
            textView.selectedRange = NSRange(location: 14, length: 0)
            textView.delegate?.textViewDidChangeSelection?(textView)
            #expect(textView.attributedText.length == 1)
            #expect(textView.attributedText.attribute(.attachment, at: 0, effectiveRange: nil) is CustomEmojiTextAttachment)
        }
    }
}
