import Foundation
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

/// Chat-list rows and reply quotes must show markdown messages as clean plain
/// text — syntax dropped, content kept — without changing anything for
/// records that carry no parsed tokens.
struct MarkdownPlainTextTests {

    private func doc(_ blocks: [MarkdownBlockFfi]) -> MarkdownDocumentFfi {
        MarkdownDocumentFfi(blocks: blocks, truncated: false)
    }

    @Test func detailsPreserveSummaryAndBodyInPreviews() {
        let document = doc([.details(
            summary: [.text(content: "Summary")], open: false,
            body: [.paragraph(inlines: [.text(content: "Body")])], blankLinesBefore: Data()
        )])
        #expect(MarkdownPlainText.flatten(document) == "Summary Body")
    }

    @Test func stylingSyntaxIsDroppedAndTextKept() {
        let flattened = MarkdownPlainText.flatten(doc([
            .paragraph(inlines: [
                .strong(children: [.text(content: "a")]),
                .softBreak,
                .emph(children: [.text(content: "b")]),
                .strikethrough(children: [.text(content: "c")]),
            ])
        ]))
        #expect(flattened == "a b c")
    }

    @Test func linksReduceToLabelsAndImagesToAlt() {
        let flattened = MarkdownPlainText.flatten(doc([
            .paragraph(inlines: [
                .link(dest: "https://example.com", title: nil, children: [.text(content: "label")], classification: .web,
                      verdict: externalLinkVerdict("https://example.com")),
                .image(dest: "https://example.com/i.png", title: nil, alt: [.text(content: "alt")], classification: .web),
                .autolink(url: "https://auto.example", kind: .uri, classification: .web,
                          verdict: externalLinkVerdict("https://auto.example")),
            ])
        ]))
        #expect(flattened == "label alt https://auto.example")
    }

    @Test func blocksJoinWithSingleSpacesAndCodeIsVerbatim() {
        let flattened = MarkdownPlainText.flatten(doc([
            .heading(level: 1, inlines: [.text(content: "Title")]),
            .paragraph(inlines: [.text(content: "body")]),
            .codeBlock(kind: .fenced, info: "swift", content: "let x = 1\nlet y = 2\n"),
            .thematicBreak,
            .listBlock(kind: .bullet(marker: "-"), tight: true, items: [
                MarkdownListItemFfi(blocks: [.paragraph(inlines: [.text(content: "item")])], checked: false)
            ]),
        ]))
        #expect(flattened == "Title body let x = 1 let y = 2 item")
    }

    @Test func tablesFlattenHeaderAndRows() {
        let flattened = MarkdownPlainText.flatten(doc([
            .table(
                alignments: [.none, .none],
                header: [
                    MarkdownTableCellFfi(inlines: [.text(content: "h1")]),
                    MarkdownTableCellFfi(inlines: [.text(content: "h2")]),
                ],
                rows: [[
                    MarkdownTableCellFfi(inlines: [.text(content: "a")]),
                    MarkdownTableCellFfi(inlines: [.text(content: "b")]),
                ]]
            )
        ]))
        #expect(flattened == "h1 h2 a b")
    }

    @Test func emptyTableCellsConsumeNodeBudgetBeforeTrailingContent() {
        let emptyCell = MarkdownTableCellFfi(inlines: [])
        let rows = Array(repeating: [emptyCell], count: 2500)
        let flattened = MarkdownPlainText.flatten(doc([
            .table(alignments: [.none], header: [], rows: rows),
            .paragraph(inlines: [.text(content: "tail")]),
        ]))

        #expect(flattened == nil)
    }

    @Test func emptyListItemsConsumeNodeBudgetBeforeTrailingContent() {
        // A list whose items carry no blocks must still charge one node per
        // item, so a hostile message with a huge empty-item list exhausts the
        // budget instead of looping unbounded on the MainActor (issue #228).
        let emptyItem = MarkdownListItemFfi(blocks: [], checked: false)
        let items = Array(repeating: emptyItem, count: 2500)
        let flattened = MarkdownPlainText.flatten(doc([
            .listBlock(kind: .bullet(marker: "-"), tight: true, items: items),
            .paragraph(inlines: [.text(content: "tail")]),
        ]))

        #expect(flattened == nil)
    }

    @Test func giantTextNodeIsCappedBeforeWhitespaceCollapse() {
        let flattened = MarkdownPlainText.flatten(doc([
            .paragraph(inlines: [
                .text(content: String(repeating: "a", count: 10_000)),
                .text(content: "tail"),
            ])
        ]))

        #expect(flattened?.count == 1000)
        #expect(flattened?.allSatisfy { $0 == "a" } == true)
    }

    @Test func manyNodesRespectCharacterAndScalarBudgetsWithUnicodeWhitespace() throws {
        let inlines = Array(repeating: MarkdownInlineFfi.text(content: "word"), count: 600)
        let flattened = try #require(MarkdownPlainText.flatten(doc([.paragraph(inlines: inlines)])))
        #expect(flattened.count <= 1000)
        #expect(flattened.hasPrefix("word word"))
        #expect(flattened.hasSuffix("word"))

        let spaced = MarkdownPlainText.flatten(doc([
            .paragraph(inlines: [
                .text(content: "\u{00A0} alpha \r\n\t\u{2003} beta \n"),
                .text(content: "   "),
                .text(content: "gamma"),
            ])
        ]))
        #expect(spaced == "alpha beta gamma")

        // Leading whitespace past the 8x scalar budget is dropped before reaching trailing text.
        let whitespaceFlood = String(repeating: " ", count: 9_000) + "tail"
        #expect(MarkdownPlainText.flatten(doc([.paragraph(inlines: [.text(content: whitespaceFlood)])])) == nil)
    }

    @Test func combiningMarkAfterSpaceFitsInTheLastThreeCharacters() {
        let prefix = String(repeating: "x", count: 996)
        let result = MarkdownPlainText.flatten(doc([.paragraph(inlines: [
            .text(content: prefix), .text(content: "a \u{301}b"),
        ])]))
        #expect(result == prefix + " a \u{301}b")
    }

    @Test func nostrEntitiesTruncate() {
        let bech32 = "npub1" + String(repeating: "q", count: 58)
        let flattened = MarkdownPlainText.flatten(doc([
            .paragraph(inlines: [.nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: bech32))])
        ]))
        #expect(flattened == "@npub1qqq…qqqq")
    }

    @Test func mentionsResolveToDisplayNamesInPreviews() {
        let bech32 = "npub1" + String(repeating: "q", count: 58)
        let flattened = MarkdownPlainText.flatten(
            doc([
                .paragraph(inlines: [
                    .text(content: "ping"),
                    .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: bech32)),
                ])
            ]),
            mentionDisplayName: { _ in "Jeff" }
        )
        #expect(flattened == "ping @Jeff")
    }

    @Test func messageBubblePlainFallbackResolvesMentionDisplayNames() {
        let bech32 = "npub1" + String(repeating: "q", count: 58)
        let record = AppMessageRecordFfi(
            messageIdHex: "01",
            direction: "received",
            groupIdHex: "aa",
            sender: "11",
            plaintext: "nostr:\(bech32)",
            contentTokens: doc([
                .paragraph(inlines: [
                    .nostrMention(
                        entity: MarkdownNostrEntityFfi(
                            hrp: .npub,
                            bech32: bech32
                        )
                    )
                ])
            ]),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 1,
            receivedAt: 1
        )

        let body = MessageBubble.bodyText(
            for: record,
            hasMediaItems: false,
            mentionDisplayName: { entity in
                entity.bech32 == bech32 ? "Jeff" : nil
            }
        )

        #expect(body == "@Jeff")
    }

    @Test func detailsFlattensSummaryThenBody() {
        let flattened = MarkdownPlainText.flatten(doc([
            .details(
                summary: [.text(content: "Spoiler")],
                open: false,
                body: [.paragraph(inlines: [.text(content: "hidden body")])],
                blankLinesBefore: Data([0])
            )
        ]))
        #expect(flattened == "Spoiler hidden body")
    }

    @Test func emptyDocumentsFlattenToNil() {
        #expect(MarkdownPlainText.flatten(MarkdownDocumentFfi.emptyDocument) == nil)
        #expect(MarkdownPlainText.flatten(doc([.paragraph(inlines: [.softBreak])])) == nil)
    }

    @Test func flattenedOutputComposesWithSingleLineSanitizer() throws {
        let flattened = MarkdownPlainText.flatten(doc([
            .paragraph(inlines: [
                .strong(children: [.text(content: "bidi\u{202E}safe")]),
                .hardBreak,
                .text(content: String(repeating: "x", count: 300)),
            ])
        ]))
        let result = try #require(ContentSanitizer.singleLine(flattened, maxLength: 140))
        #expect(result.hasPrefix("bidisafe x"))
        #expect(result.count == 140)
        #expect(!result.contains("\u{202E}"))
    }

    @Test func previewBodyFlattensWhenTokensPresent() {
        let preview = ChatListMessagePreviewFfi(
            groupSystem: nil,
            messageIdHex: "01",
            sender: "11",
            senderDisplayName: nil,
            plaintext: "**bold** _text_",
            contentTokens: doc([
                .paragraph(inlines: [
                    .strong(children: [.text(content: "bold")]),
                    .softBreak,
                    .emph(children: [.text(content: "text")]),
                ])
            ]),
            kind: MessageSemantics.kindChat,
            timelineAt: 1,
            deleted: false
        )
        #expect(MessagePreview.body(preview) == "bold text")
    }

    @Test func previewBodyIsUnchangedWhenTokensEmpty() {
        let raw = "**bold** _text_"
        let preview = ChatListMessagePreviewFfi(
            groupSystem: nil,
            messageIdHex: "01",
            sender: "11",
            senderDisplayName: nil,
            plaintext: raw,
            kind: MessageSemantics.kindChat,
            timelineAt: 1,
            deleted: false
        )
        #expect(MessagePreview.body(preview) == raw)
    }

    @Test func replyPreviewBodyFlattensWhenTokensPresent() {
        let preview = TimelineReplyPreviewFfi(
            messageIdHex: "01",
            replyToMessageIdHex: nil,
            sender: "11",
            plaintext: "`code` reply",
            contentTokens: doc([
                .paragraph(inlines: [
                    .code(content: "code"),
                    .text(content: " reply"),
                ])
            ]),
            kind: MessageSemantics.kindChat,
            sticker: nil,
            mediaJson: nil,
            media: [],
            deleted: false,
            deletionSource: .unknown,
            invalidationStatus: nil,
            thread: nil,
            retentionSeconds: nil,
            retentionExpiresAt: nil
        )
        #expect(MessagePreview.body(preview) == "code reply")
    }
}
