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

            // Cutting a mixed selection updates both the injected clipboard and the bound draft string.
            var clipboardText: String?
            textView.writeClipboardString = { clipboardText = $0 }
            textView.selectedRange = NSRange(location: 0, length: 2)
            textView.cut(nil)
            await Task.yield()
            #expect(clipboardText == ":marmot_angry: ")
            #expect(box.text == "Hey")

            // Re-insert and verify backspace at the end of an attachment removes the whole token.
            box.text = ":marmot_angry: Hey"
            controller.rootView = makeRoot()
            controller.view.layoutIfNeeded()
            textView.selectedRange = NSRange(location: 1, length: 0)
            textView.deleteBackward()
            await Task.yield()
            #expect(box.text == " Hey")
        }
    }

    @Test func customEmojiStoreRetriesAfterNoteLocalBytesStored() async throws {
        let scope = CustomEmojiScope(accountRef: "acc", runtimeGeneration: 1, groupIdHex: "group")
        var shouldSucceed = false
        let expectedData = Data([1, 2, 3])
        let expectedSha256 = "039058c6f2c0cb492c533b0a4d14ef77cc0f78abccced5287d84a1a2011cfb81"
        let expectedImage = makeTestImage()
        let lockdown = LockdownModeStore(
            defaults: UserDefaults(suiteName: "ComposerCustomEmojiPreviewTests.\(UUID().uuidString)")!,
            detect: { false },
            onChange: {}
        )

        let store = ConversationCustomEmojiStore(
            scopeProvider: { scope },
            loadData: { _ in
                if shouldSucceed { return expectedData }
                throw NSError(domain: "test", code: 1)
            },
            decode: { _, _, _ in expectedImage },
            lockdownMode: lockdown
        )

        let reference = CustomEmojiFixtures.reference(
            url: "https://blossom.example.com/emoji",
            sha: expectedSha256
        )
        let item = try #require(
            CustomEmojiFixtures.attachments([.accepted(attachmentIndex: 0, reference: reference)]).first
        )

        let first = await store.inlineImage(for: item, pixelSize: 20, scale: 1, policyRevision: "rev1")
        #expect(first == nil)

        shouldSucceed = true
        // Without noteLocalBytesStored, the cached failure suppresses retry under the same policyRevision.
        let stillSuppressed = await store.inlineImage(for: item, pixelSize: 20, scale: 1, policyRevision: "rev1")
        #expect(stillSuppressed == nil)

        let revisionBefore = store.localBytesRevision
        store.noteLocalBytesStored()
        #expect(store.localBytesRevision == revisionBefore + 1)

        let retried = await store.inlineImage(for: item, pixelSize: 20, scale: 1, policyRevision: "rev1")
        #expect(retried != nil)
    }
}
