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
        #expect(SharedMediaLibraryPresentation.normalizedLink("ftp://example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("ws://relay.example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("wss://relay.example.com/inbox") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("https://") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("example.com") == nil)
        let oversized = "https://example.com/" + String(repeating: "x", count: 2100)
        #expect(SharedMediaLibraryPresentation.normalizedLink(oversized) == nil)
    }

    /// A web scheme buried inside a token is not a link: the Links tab must not
    /// list (and offer to open) the tail of a `javascript:` URL as if the
    /// message had linked to it.
    @Test func ignoresWebSchemesEmbeddedMidToken() {
        #expect(SharedMediaLibraryPresentation.normalizedLink("javascript:alert(1)//HTTPs://player.twitch.tv/abc") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("[x](javascript:alert(1)//https://bank.example)") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("evilhttps://example.com") == nil)
        #expect(SharedMediaLibraryPresentation.normalizedLink("label](HTTPS://example.com/docs)") == "HTTPS://example.com/docs")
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
    }
}
