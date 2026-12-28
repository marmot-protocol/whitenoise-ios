import Foundation
import Synchronization
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

struct SharedMediaLibraryPresentationTests {
    @Test func extractsHttpLinksFromChatMessagesOnly() {
        let records = [
            record("m1", kind: 9, content: "look at https://example.com/page and http://other.example.org", at: 20),
            record("m2", kind: 1210, content: "https://ignored.example.com", at: 15),
            record("m3", kind: 9, content: "no links here", at: 10),
        ]

        let links = SharedMediaLibraryPresentation.linkItems(from: records)

        #expect(links.map(\.urlString) == ["https://example.com/page", "http://other.example.org"])
        #expect(links.allSatisfy { $0.messageIdHex == "m1" })
        #expect(links.first?.timelineAt == 20)
    }

    @Test func extractsMarkdownDestinationsAndFlagsInternationalizedHosts() {
        let records = [
            record(
                "m1",
                kind: 9,
                content: "see [docs](https://example.com/docs) and https://xn--e1awd7f.example/x and https://p\u{0430}ypal.com/login and https://münchen.example/path",
                at: 4
            )
        ]

        let links = SharedMediaLibraryPresentation.linkItems(from: records)

        #expect(links.map(\.urlString) == [
            "https://example.com/docs",
            "https://xn--e1awd7f.example/x",
            "https://p\u{0430}ypal.com/login",
            "https://münchen.example/path",
        ])
        #expect(links.map(\.hasInternationalizedHost) == [false, true, true, true])
    }

    @Test func trimsWrappingPunctuationAndValidatesShape() {
        #expect(SharedMediaLibraryPresentation.normalizedLink("(https://example.com/a).") == "https://example.com/a")
        #expect(SharedMediaLibraryPresentation.normalizedLink("\"https://example.com\"") == "https://example.com")
        #expect(SharedMediaLibraryPresentation.normalizedLink("www.example.com/guide") == "https://www.example.com/guide")
        #expect(SharedMediaLibraryPresentation.normalizedLink("(www.example.com/a).") == "https://www.example.com/a")
        #expect(SharedMediaLibraryPresentation.normalizedLink("[docs](www.example.com/docs)") == "https://www.example.com/docs")
        #expect(SharedMediaLibraryPresentation.normalizedLink("ftp://example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("ws://relay.example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("wss://relay.example.com/inbox") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("https://") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("www.") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("www..com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("example.com") == nil)
        let oversized = "https://example.com/" + String(repeating: "x", count: 2100)
        #expect(SharedMediaLibraryPresentation.normalizedLink(oversized) == nil)
    }

    /// A web scheme buried inside a token is not a link: the Links tab must not
    /// list (and offer to open) the tail of a `javascript:` URL as if the
    /// message had linked to it.
    @Test func ignoresWebSchemesEmbeddedMidToken() {
        #expect(SharedMediaLibraryPresentation.normalizedLink("javascript:alert(1)//HTTPs://player.twitch.tv/abc") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("javascript:alert(1)//www.example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("[x](javascript:alert(1)//https://bank.example)") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("[x](javascript:alert(1)//www.bank.example)") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("evilhttps://example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("evilwww.example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("label](HTTPS://example.com/docs)") == "HTTPS://example.com/docs")
        #expect(SharedMediaLibraryPresentation.normalizedLink("label](WWW.example.com/docs)") == "https://WWW.example.com/docs")
    }

    @Test func deduplicatesRepeatedLinksWithinAMessageButNotAcrossMessages() {
        let records = [
            record("m1", kind: 9, content: "https://example.com https://EXAMPLE.com", at: 9),
            record("m2", kind: 9, content: "https://example.com", at: 5),
        ]

        let links = SharedMediaLibraryPresentation.linkItems(from: records)

        #expect(links.count == 2)
        #expect(Set(links.map(\.messageIdHex)) == ["m1", "m2"])
    }

    @Test func emptyMessageIdsStillProduceUniqueLinkItemIds() {
        let records = [
            record("", kind: 9, content: "https://one.example/path", at: 9),
            record("", kind: 9, content: "https://two.example/path", at: 5),
        ]

        let links = SharedMediaLibraryPresentation.linkItems(from: records)

        #expect(links.count == 2)
        #expect(Set(links.map(\.id)).count == 2)
    }

    @Test func boundsDisplayTextForHostileUrls() {
        let long = "https://example.com/" + String(repeating: "a", count: 500)
        let links = SharedMediaLibraryPresentation.linkItems(from: [record("m1", kind: 9, content: long, at: 1)])

        #expect(links.count == 1)
        #expect((links.first?.display.count ?? 0) <= 120)
    }

    @Test func splitsVoiceFromFilesByAttachmentKind() {
        let items = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("voice-message", mediaType: "audio/mp4", fileName: "note.m4a", timestamp: 30),
            libraryMediaRecord("document-message", mediaType: "application/pdf", fileName: "notes.pdf", timestamp: 20),
            libraryMediaRecord("image-message", mediaType: "image/jpeg", fileName: "photo.jpg", timestamp: 10),
        ])

        let voice = SharedMediaLibraryPresentation.voiceItems(from: items)
        let files = SharedMediaLibraryPresentation.fileItems(from: items)

        #expect(voice.map(\.attachment.fileName) == ["note.m4a"])
        #expect(files.map(\.attachment.fileName) == ["notes.pdf"])
    }

    @Test func itemsCarryTheirOwningMessageForJumpNavigation() {
        let items = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("message-a", mediaType: "image/jpeg", fileName: "a.jpg", timestamp: 5)
        ])

        #expect(items.first?.messageIdHex == "message-a")
    }

    @Test func groupsItemsIntoMonthSectionsPreservingNewestFirstOrder() {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC") ?? .current
        // 2026-06-15 and 2026-06-01 share a section; 2026-05-20 gets its own;
        // an undated item collects in a trailing section.
        let items = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("a", mediaType: "image/jpeg", fileName: "a.jpg", timestamp: 1781740800),
            libraryMediaRecord("b", mediaType: "image/jpeg", fileName: "b.jpg", timestamp: 1780531200),
            libraryMediaRecord("c", mediaType: "image/jpeg", fileName: "c.jpg", timestamp: 1779580800),
            libraryMediaRecord("d", mediaType: "image/jpeg", fileName: "d.jpg", timestamp: 0),
        ])

        let sections = SharedMediaLibraryPresentation.monthSections(
            items,
            calendar: calendar,
            locale: Locale(identifier: "en_US")
        )

        #expect(sections.count == 3)
        #expect(sections[0].items.map(\.attachment.fileName) == ["a.jpg", "b.jpg"])
        #expect(sections[0].title == "June 2026")
        #expect(sections[1].items.map(\.attachment.fileName) == ["c.jpg"])
        #expect(sections[2].items.map(\.attachment.fileName) == ["d.jpg"])
    }

    @Test func monthTitleTracksLocaleAndTimeZoneAtMonthBoundary() throws {
        // July 1 at midnight UTC is still June on the US west coast.
        let items = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("a", mediaType: "image/jpeg", fileName: "a.jpg", timestamp: 1782864000)
        ])
        func title(_ language: String, hoursFromUTC: Int) throws -> String {
            var calendar = Calendar(identifier: .gregorian)
            calendar.timeZone = try #require(TimeZone(secondsFromGMT: hoursFromUTC * 3600))
            let sections = SharedMediaLibraryPresentation.monthSections(
                items, calendar: calendar, locale: Locale(identifier: language)
            )
            return try #require(sections.first?.title)
        }

        let july = try title("en_US", hoursFromUTC: 0)
        #expect(july == "July 2026")
        let june = try title("en_US", hoursFromUTC: -7)
        #expect(june == "June 2026")
        let french = try title("fr_FR", hoursFromUTC: 0)
        #expect(french != july)
        let restored = try title("en_US", hoursFromUTC: 0)
        #expect(restored == july)
    }

    private func record(
        _ messageIdHex: String,
        kind: UInt64,
        content: String,
        at timelineAt: UInt64
    ) -> SharedMediaLibraryPresentation.LinkScanRecord {
        SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: messageIdHex,
            kind: kind,
            content: content,
            timelineAt: timelineAt
        )
    }
}

private func libraryMediaRecord(
    _ messageID: String,
    mediaType: String,
    fileName: String,
    timestamp: UInt64
) -> MediaRecordFfi {
    let hashSeed = String(messageID.utf8.reduce(0) { $0 &+ UInt64($1) }, radix: 16)
    let hash = String(repeating: "0", count: max(0, 64 - hashSeed.count)) + hashSeed
    return MediaRecordFfi(
        messageIdHex: messageID,
        attachmentIndex: 0,
        direction: "received",
        groupIdHex: String(repeating: "ab", count: 32),
        sender: String(repeating: "cd", count: 32),
        reference: MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/media")],
            ciphertextSha256: String(repeating: "1", count: 64),
            plaintextSha256: hash,
            nonceHex: String(repeating: "2", count: 24),
            fileName: fileName,
            mediaType: mediaType,
            version: .v1,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil
        ),
        caption: nil,
        recordedAt: timestamp,
        receivedAt: timestamp
    )
}

extension SharedMediaLibraryPresentationTests {
    @Test func monthSectionsDoNotReorderNonMonotonicDisplayDates() {
        let june = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("june", mediaType: "image/jpeg", fileName: "june.jpg", timestamp: 1781740800)
        ])[0]
        let may = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("may", mediaType: "image/jpeg", fileName: "may.jpg", timestamp: 1779580800)
        ])[0]
        let laterJune = GroupSharedMediaPresentation.items(from: [
            libraryMediaRecord("later-june", mediaType: "image/jpeg", fileName: "later.jpg", timestamp: 1780531200)
        ])[0]
        let canonical = [june, may, laterJune]
        let sections = SharedMediaLibraryPresentation.monthSections(canonical)
        #expect(sections.flatMap(\.items).map(\.id) == canonical.map(\.id))
        #expect(Set(sections.map(\.id)).count == sections.count)
    }

    @Test func scanLinksWalksAscendingPagesBackwardsUsingFirstRowAndPreservesNewestFirstOrder() async throws {
        // 210 ascending messages across two pages (newest page: 11...210, older page: 1...10).
        let newerPage = (11...210).map { index in
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-\(index)",
                kind: 9,
                content: index == 205 ? "check https://newer.example" : "hello \(index)",
                timelineAt: UInt64(index)
            )
        }
        let olderPage = (1...10).map { index in
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-\(index)",
                kind: 9,
                content: index == 3 ? "see https://older.example" : "hello \(index)",
                timelineAt: UInt64(index)
            )
        }

        let cursors = Mutex<[(UInt64?, String?)]>([])
        let result = try #require(await SharedMediaLibraryPresentation.scanLinks(messageLimit: 2000) { before, beforeId in
            cursors.withLock { $0.append((before, beforeId)) }
            if before == nil {
                return .init(messages: newerPage, hasMoreBefore: true)
            }
            #expect(before == 11)
            #expect(beforeId == "m-11")
            return .init(messages: olderPage, hasMoreBefore: false)
        })

        #expect(cursors.withLock { $0.count } == 2)
        #expect(!result.isTruncated)
        #expect(result.links.map(\.urlString) == ["https://newer.example", "https://older.example"])
    }

    @Test func scanLinksStopsImmediatelyOnFirstLinkWhenRequested() async throws {
        let pageCalls = Mutex(0)
        let page = [
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-1", kind: 9, content: "first https://one.example", timelineAt: 10
            ),
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-2", kind: 9, content: "second https://two.example", timelineAt: 20
            ),
        ]
        let result = try #require(await SharedMediaLibraryPresentation.scanLinks(
            messageLimit: 2000,
            stopAfterFirstLink: true
        ) { _, _ in
            pageCalls.withLock { $0 += 1 }
            return .init(messages: page, hasMoreBefore: true)
        })
        #expect(pageCalls.withLock { $0 } == 1)
        #expect(!result.isTruncated)
        #expect(result.links.count == 1)
    }

    @Test func linkExtractionIncludesKind1111RepliesWithParentAndExcludesOrphanKind1111() {
        let parentTag = MessageTagFfi(values: ["e", String(repeating: "a", count: 64)])
        #expect(SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: 9, tags: []))
        #expect(SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: 1111, tags: [parentTag]))
        #expect(!SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: 1111, tags: []))
        #expect(!SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: 7, tags: [parentTag]))

        let records = [
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "reply",
                kind: 1111,
                content: "See https://thread-reply.example",
                timelineAt: 20,
                isLinkEligible: SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: 1111, tags: [parentTag])
            ),
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "orphan",
                kind: 1111,
                content: "Ignore https://orphan.example",
                timelineAt: 10,
                isLinkEligible: SharedMediaLibraryPresentation.isLinkEligibleMessage(kind: 1111, tags: [])
            ),
        ]
        #expect(SharedMediaLibraryPresentation.linkItems(from: records).map(\.urlString) == [
            "https://thread-reply.example",
        ])
    }

    @Test func scanLinksMarksIncompletePagesEmptyOverflowAndStalledCursorsAsTruncated() async throws {
        // Empty page with hasMoreBefore == true must be treated as truncated, never complete.
        let emptyOverflow = try #require(await SharedMediaLibraryPresentation.scanLinks { _, _ in
            .init(messages: [], hasMoreBefore: true)
        })
        #expect(emptyOverflow.isTruncated)
        #expect(emptyOverflow.links.isEmpty)

        // Stalled cursor while hasMoreBefore == true must be treated as truncated.
        let stuck = SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: "m-1", kind: 9, content: "https://stuck.example", timelineAt: 10
        )
        let stalled = try #require(await SharedMediaLibraryPresentation.scanLinks { _, _ in
            .init(messages: [stuck], hasMoreBefore: true)
        })
        #expect(stalled.isTruncated)

        // Reaching messageLimit while hasMoreBefore == true marks the scan truncated.
        let capped = try #require(await SharedMediaLibraryPresentation.scanLinks(messageLimit: 1) { _, _ in
            .init(messages: [stuck], hasMoreBefore: true)
        })
        #expect(capped.isTruncated)
        #expect(capped.nextCursor == .init(before: 10, beforeMessageId: "m-1"))
    }

    @Test func extractsBareWWWAndMarkdownASTLinksExcludingCodeAndNonWebSchemes() {
        let astRecord = SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: "m-ast",
            kind: 9,
            content: "raw ignored text https://code.example",
            timelineAt: 30,
            markdown: MarkdownDocumentFfi(
                blocks: [
                    .paragraph(inlines: [
                        .link(
                            dest: "https://docs.example.org/spec",
                            title: nil,
                            children: [.text(content: "Full Spec")],
                            classification: .web,
                            verdict: .external(url: "https://docs.example.org/spec", displayHost: nil, confirmationReasons: [])
                        ),
                        .text(content: " "),
                        .autolink(
                            url: "www.münchen.example/guide",
                            kind: .www,
                            classification: .web,
                            verdict: .external(url: "https://www.münchen.example/guide", displayHost: nil, confirmationReasons: [])
                        ),
                        .text(content: " "),
                        .autolink(
                            url: "mailto:user@example.com",
                            kind: .email,
                            classification: .contact,
                            verdict: .external(url: "mailto:user@example.com", displayHost: nil, confirmationReasons: [])
                        ),
                        .code(content: "https://code-only.example"),
                    ]),
                    .codeBlock(kind: .fenced, info: "", content: "https://fenced-code.example"),
                ],
                truncated: false
            )
        )
        let plainWWW = SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: "m-www",
            kind: 9,
            content: "check www.example.org/help and [Guide](www.example.net/start)",
            timelineAt: 20
        )

        let links = SharedMediaLibraryPresentation.linkItems(from: [astRecord, plainWWW])

        #expect(links.map(\.urlString) == [
            "https://docs.example.org/spec",
            "https://www.münchen.example/guide",
            "https://www.example.org/help",
            "https://www.example.net/start",
        ])
        #expect(links.map(\.hasInternationalizedHost) == [false, true, false, false])
    }

    @Test func markdownLinkExtractionBoundsHostileEmptyCellTablesWithSharedNodeBudget() {
        let emptyCell = MarkdownTableCellFfi(inlines: [])
        let emptyRow = Array(repeating: emptyCell, count: 10)
        // 250 rows * 10 empty cells + row nodes = 2,750+ nodes > maxMarkdownNodes (2,000),
        // so the shared node budget stops traversal before reaching the trailing link.
        let hostileTable = MarkdownBlockFfi.table(
            alignments: Array(repeating: .none, count: 10),
            header: emptyRow,
            rows: Array(repeating: emptyRow, count: 250)
        )
        let trailingLink = MarkdownBlockFfi.paragraph(inlines: [
            .autolink(
                url: "https://past-budget.example",
                kind: .uri,
                classification: .web,
                verdict: .external(url: "https://past-budget.example", displayHost: nil, confirmationReasons: [])
            ),
        ])
        let leadingLink = MarkdownBlockFfi.paragraph(inlines: [
            .autolink(
                url: "https://within-budget.example",
                kind: .uri,
                classification: .web,
                verdict: .external(url: "https://within-budget.example", displayHost: nil, confirmationReasons: [])
            ),
        ])
        let record = SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: "m-hostile-table",
            kind: 9,
            content: "table",
            timelineAt: 30,
            markdown: MarkdownDocumentFfi(blocks: [leadingLink, hostileTable, trailingLink], truncated: false)
        )

        let links = SharedMediaLibraryPresentation.linkItems(from: [record])
        #expect(links.map(\.urlString) == ["https://within-budget.example"])
    }

    @Test func truncatedMarkdownFallbackExcludesFencedAndInlineCodeWhilePreservingValidLinks() {
        let content = """
        Read https://outside-before.example and `https://inline-single.example`
        plus `` `https://inline-double.example` `` and ```https://inline-triple.example```
        Unmatched ` backtick before www.valid-after-tick.example/docs

        ```swift
        let url = "https://fenced-backtick.example/secret"
        ```

        ~~~
        https://fenced-tilde.example/ignored
        ~~~

        > ```
        > https://quoted-fenced.example/ignored
        > ```

        > ~~~
        > https://unclosed-quoted-fence.example/ignored

        https://after-quote-ended.example/visible

        \\` https://escaped-ticks.example/visible \\` and `https://real-code-backslash.example\\`

        Check [Guide](https://outside-after.example/guide)

        ```
        https://unclosed-fence.example/ignored
        """
        let truncatedAst = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .autolink(
                        url: "https://outside-before.example",
                        kind: .uri,
                        classification: .web,
                        verdict: .external(url: "https://outside-before.example", displayHost: nil, confirmationReasons: [])
                    ),
                ]),
            ],
            truncated: true
        )
        let record = SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: "m-truncated-code",
            kind: 9,
            content: content,
            timelineAt: 40,
            markdown: truncatedAst
        )

        let links = SharedMediaLibraryPresentation.linkItems(from: [record])
        #expect(links.map(\.urlString) == [
            "https://outside-before.example",
            "https://www.valid-after-tick.example/docs",
            "https://after-quote-ended.example/visible",
            "https://escaped-ticks.example/visible",
            "https://outside-after.example/guide",
        ])

        // Adversarial unmatched backticks remain bounded and linear.
        let hostileTicks = String(repeating: "` `` ``` ", count: 2_000) + " https://after-hostile.example"
        let hostileRecord = SharedMediaLibraryPresentation.LinkScanRecord(
            messageIdHex: "m-hostile-ticks",
            kind: 9,
            content: hostileTicks,
            timelineAt: 41,
            markdown: MarkdownDocumentFfi(blocks: [], truncated: true)
        )
        let hostileLinks = SharedMediaLibraryPresentation.linkItems(from: [hostileRecord])
        #expect(hostileLinks.map(\.urlString) == ["https://after-hostile.example"])
    }

    @Test func scanLinksReturnsContinuationCursorPastMessageLimitAndFindsSoleLinkBeyond2000Messages() async throws {
        // 2,050 messages: newest 2,000 have no links; sole link lives at message #2,020.
        let total = 2050
        let allMessages = (1...total).map { index in
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-\(index)",
                kind: 9,
                content: index == 30 ? "old link www.archive.example/sole" : "chat \(index)",
                timelineAt: UInt64(index)
            )
        }
        let fetchPage: @Sendable (UInt64?, String?) async throws -> SharedMediaLibraryPresentation.LinkScanPage? = { before, _ in
            let upper = before.map { Int($0) - 1 } ?? total
            guard upper >= 1 else { return .init(messages: [], hasMoreBefore: false) }
            let lower = max(1, upper - 199)
            return .init(
                messages: Array(allMessages[(lower - 1)...(upper - 1)]),
                hasMoreBefore: lower > 1
            )
        }

        let firstBatch = try #require(await SharedMediaLibraryPresentation.scanLinks(
            messageLimit: SharedMediaLibraryPresentation.linkScanMessageLimit,
            fetchPage: fetchPage
        ))
        #expect(firstBatch.links.isEmpty)
        #expect(firstBatch.isTruncated)
        #expect(firstBatch.scannedMessageCount == 2000)
        let resumeCursor = try #require(firstBatch.nextCursor)
        #expect(resumeCursor == .init(before: 51, beforeMessageId: "m-51"))

        let secondBatch = try #require(await SharedMediaLibraryPresentation.scanLinks(
            messageLimit: SharedMediaLibraryPresentation.linkScanMessageLimit,
            startingCursor: resumeCursor,
            fetchPage: fetchPage
        ))
        #expect(!secondBatch.isTruncated)
        #expect(secondBatch.nextCursor == nil)
        #expect(secondBatch.scannedMessageCount == 50)
        #expect(secondBatch.links.map(\.urlString) == ["https://www.archive.example/sole"])
        #expect(secondBatch.links.map(\.messageIdHex) == ["m-30"])
    }

    @Test func scanLinksPreservesPartialProgressAndCursorWhenMidBatchPageFails() async throws {
        struct TransientScanError: Error {}
        let attempts = Mutex(0)
        let page1 = [
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-2", kind: 9, content: "https://newer.example", timelineAt: 20
            ),
        ]
        let page2 = [
            SharedMediaLibraryPresentation.LinkScanRecord(
                messageIdHex: "m-1", kind: 9, content: "www.older.example", timelineAt: 10
            ),
        ]
        let fetcher: @Sendable (UInt64?, String?) async throws -> SharedMediaLibraryPresentation.LinkScanPage? = { before, _ in
            if before == nil {
                return .init(messages: page1, hasMoreBefore: true)
            }
            let call = attempts.withLock { n -> Int in n += 1; return n }
            if call == 1 {
                throw TransientScanError()
            }
            return .init(messages: page2, hasMoreBefore: false)
        }

        var partialCursor: SharedMediaLibraryPresentation.LinkScanCursor?
        var partialLinks: [SharedMediaLibraryPresentation.LinkItem] = []
        do {
            _ = try await SharedMediaLibraryPresentation.scanLinks(messageLimit: 2000, fetchPage: fetcher)
            Issue.record("Expected mid-batch failure to throw LinkScanPartialError")
        } catch let error as SharedMediaLibraryPresentation.LinkScanPartialError {
            partialLinks = error.partialResult.links
            partialCursor = error.partialResult.nextCursor
            #expect(error.partialResult.isTruncated)
        }

        #expect(partialLinks.map(\.urlString) == ["https://newer.example"])
        let cursor = try #require(partialCursor)
        #expect(cursor == .init(before: 20, beforeMessageId: "m-2"))

        let resumed = try #require(await SharedMediaLibraryPresentation.scanLinks(
            messageLimit: 2000,
            startingCursor: cursor,
            fetchPage: fetcher
        ))
        #expect(!resumed.isTruncated)
        #expect(resumed.nextCursor == nil)
        #expect(resumed.links.map(\.urlString) == ["https://www.older.example"])
    }

    @MainActor
    @Test(.marmotRuntimeConcurrencyLimit)
    func sharedMediaViewModelContinuesLinksPast2000MessagesRetriesFailuresAndIsolatesAccounts() async throws {
        struct ScanFailure: Error {}
        try await withTestClient { client in
            let primary = accountSummary("primary", byte: "a1")
            let secondary = accountSummary("secondary", byte: "b2")
            let state = AppState.test(client: client)
            state.accountStore.accounts = [primary, secondary]
            state.accountStore.activeAccountRef = primary.label
            state.setPhase(.ready)

            let groupID = String(repeating: "ab", count: 32)
            let batch1Cursor = SharedMediaLibraryPresentation.LinkScanCursor(before: 51, beforeMessageId: "m-51")
            let oldLink = SharedMediaLibraryPresentation.LinkItem(
                id: "m-30#https://www.archive.example/sole",
                messageIdHex: "m-30",
                urlString: "https://www.archive.example/sole",
                display: "https://www.archive.example/sole",
                timelineAt: 30,
                hasInternationalizedHost: false
            )
            let editedLink = SharedMediaLibraryPresentation.LinkItem(
                id: "m-30#https://www.archive.example/updated",
                messageIdHex: "m-30",
                urlString: "https://www.archive.example/updated",
                display: "https://www.archive.example/updated",
                timelineAt: 30,
                hasInternationalizedHost: false
            )

            let callCount = Mutex(0)
            let pauseLatches = Mutex<(entered: TestLatch, release: TestLatch)?>(nil)
            let model = SharedMediaLibraryViewModel { _, account, _, _, _, startingCursor, shouldContinue in
                let call = callCount.withLock { n -> Int in n += 1; return n }
                if let latches = pauseLatches.withLock({ value -> (entered: TestLatch, release: TestLatch)? in
                    let current = value
                    value = nil
                    return current
                }) {
                    latches.entered.signal()
                    try await latches.release.wait()
                    guard try await shouldContinue() else { return nil }
                }
                if account == secondary.label {
                    return .init(links: [], isTruncated: false, nextCursor: nil, scannedMessageCount: 5)
                }
                switch call {
                case 1:
                    // Batch 1: 2,000 messages scanned, 0 links, cursor remaining.
                    #expect(startingCursor == nil)
                    return .init(links: [], isTruncated: true, nextCursor: batch1Cursor, scannedMessageCount: 2000)
                case 2:
                    // Continuation attempt fails transiently: must preserve cursor and stay retryable.
                    #expect(startingCursor == batch1Cursor)
                    throw ScanFailure()
                case 3:
                    // Retry continuation from the preserved cursor finds the sole older link.
                    #expect(startingCursor == batch1Cursor)
                    return .init(links: [oldLink], isTruncated: false, nextCursor: nil, scannedMessageCount: 50)
                case 4:
                    // Refresh after edit replaces the old link with the edited destination.
                    #expect(startingCursor == nil)
                    return .init(links: [editedLink], isTruncated: false, nextCursor: nil, scannedMessageCount: 2050)
                default:
                    return .init(links: [editedLink], isTruncated: false, nextCursor: nil, scannedMessageCount: 2050)
                }
            }

            // 1. First batch stops at 2,000 with 0 hits -> NOT definitive empty; offers continuation.
            await model.loadLinks(groupIdHex: groupID, using: state, enteringTab: true)
            #expect(model.links.isEmpty)
            #expect(model.hasMoreLinks)
            #expect(model.showsLoadMoreLinks)
            #expect(!model.showsDefinitiveEmptyLinks)
            #expect(model.linksError == nil)

            // 2. Failed continuation keeps cursor, surfaces retryable error, and hides duplicate Load More.
            await model.loadLinks(groupIdHex: groupID, using: state, nextPage: true)
            #expect(model.linksError != nil)
            #expect(model.hasMoreLinks)
            #expect(!model.showsLoadMoreLinks)
            #expect(model.linksCursor == batch1Cursor)
            #expect(!model.showsDefinitiveEmptyLinks)

            // 3. Retry continuation succeeds and exhausts history.
            await model.loadLinks(groupIdHex: groupID, using: state, nextPage: true)
            #expect(model.linksError == nil)
            #expect(model.links == [oldLink])
            #expect(!model.hasMoreLinks)
            #expect(!model.showsLoadMoreLinks)
            #expect(model.scannedLinksMessageCount == 2050)

            // 4. Edit projection update refreshes visible Links tab and replaces old link.
            let editUpdate = RuntimeProjectionUpdateFfi(
                accountIdHex: primary.accountIdHex,
                accountLabel: primary.label,
                update: TimelineProjectionUpdateFfi(
                    groupIdHex: groupID,
                    messages: [],
                    changes: [.upsert(
                        trigger: .messageEditedOrReprojected,
                        message: timelineRecord(
                            messageIdHex: "m-30",
                            plaintext: "updated www.archive.example/updated",
                            timelineAt: 30
                        )
                    )],
                    chatListRow: nil,
                    chatListTrigger: .lastMessageContentChanged
                )
            )
            await model.observeProjectionUpdate(editUpdate, groupIdHex: groupID, using: state, isLinksTabVisible: true)
            #expect(model.links == [editedLink])

            // 5. Hidden-tab invalidation cancels an in-flight scan so stale links are never written.
            let invalidationEntered = TestLatch()
            let invalidationRelease = TestLatch()
            pauseLatches.withLock { $0 = (invalidationEntered, invalidationRelease) }
            let invalidatedScan = Task { @MainActor in
                await model.loadLinks(groupIdHex: groupID, using: state, force: true)
            }
            try await invalidationEntered.wait()
            await model.invalidateLinks(groupIdHex: groupID, using: state, isLinksTabVisible: false)
            invalidationRelease.signal()
            await invalidatedScan.value
            #expect(model.links.isEmpty)
            #expect(!model.showsDefinitiveEmptyLinks)

            // 6. Account switch while a scan is in flight discards primary's links and reaches definitive empty for secondary.
            let switchEntered = TestLatch()
            let switchRelease = TestLatch()
            pauseLatches.withLock { $0 = (switchEntered, switchRelease) }
            let staleScan = Task { @MainActor in
                await model.loadLinks(groupIdHex: groupID, using: state, force: true)
            }
            try await switchEntered.wait()
            state.accountStore.activeAccountRef = secondary.label
            await model.loadLinks(groupIdHex: groupID, using: state, enteringTab: true)
            switchRelease.signal()
            await staleScan.value

            #expect(model.scope?.account == secondary.label)
            #expect(model.links.isEmpty)
            #expect(!model.hasMoreLinks)
            #expect(model.showsDefinitiveEmptyLinks)
        }
    }
}
