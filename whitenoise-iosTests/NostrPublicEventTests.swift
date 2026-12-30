import Foundation
import MarmotKit
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

@Suite(.serialized)
@MainActor
struct NostrPublicEventTests {
    nonisolated private static let sampleEventIDHex = "f05b643c25d66e3b079d20538bb980aa0cc222f03f829552dc4eb3c1d8efefd1"
    nonisolated private static let sampleAuthorHex = "1111111111111111111111111111111111111111111111111111111111111111"
    nonisolated private static let sampleSlug = "white-noise-in-2026-in-your-words"

    private static let validPNGData: Data = {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        return renderer.pngData { context in
            UIColor.systemBlue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
    }()

    private func makeEventJSON(
        id: String = sampleEventIDHex,
        pubkey: String = sampleAuthorHex,
        createdAt: Int64 = 1_767_225_600,
        kind: Int = 30_023,
        tags: [[String]],
        content: String
    ) throws -> String {
        let object: [String: Any] = [
            "id": id,
            "pubkey": pubkey,
            "created_at": createdAt,
            "kind": kind,
            "tags": tags,
            "content": content,
        ]
        let data = try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
        return try #require(String(data: data, encoding: .utf8))
    }

    private func makeSampleNaddr() throws -> String {
        let bech32 = try #require(
            NostrPublicEventReference.encodeNaddr(
                identifier: Self.sampleSlug,
                authorPubkeyHex: Self.sampleAuthorHex,
                kind: 30_023,
                relays: ["wss://relay.example.com"]
            )
        )
        return "nostr:\(bech32)"
    }

    private func makeArticleDocumentWithEightInlineImages(
        coverURL: String,
        bodyImageURLs: [String]
    ) -> MarkdownDocumentFfi {
        var blocks: [MarkdownBlockFfi] = [
            .paragraph(inlines: [
                .text(content: "Opening paragraph with "),
                .link(
                    dest: "https://example.com/report",
                    title: nil,
                    children: [.text(content: "ordinary web link")],
                    classification: .web,
                    verdict: .external(
                        url: "https://example.com/report",
                        displayHost: MarkdownLinkDisplayHostFfi(ascii: "example.com", unicode: "example.com"),
                        confirmationReasons: []
                    )
                ),
                .text(content: " and unsafe image "),
                .image(
                    dest: "http://127.0.0.1/private.png",
                    title: nil,
                    alt: [.text(content: "Unsafe local")],
                    classification: .web
                ),
            ]),
        ]

        for (index, url) in bodyImageURLs.enumerated() {
            blocks.append(
                .paragraph(inlines: [
                    .text(content: "Section \(index + 1) prose."),
                ])
            )
            blocks.append(
                .paragraph(inlines: [
                    .image(
                        dest: url,
                        title: nil,
                        alt: [.text(content: "Diagram \(index + 1)")],
                        classification: .web
                    ),
                ])
            )
        }

        blocks.append(
            .paragraph(inlines: [
                .text(content: "Closing thoughts after all eight figures. Cover URL: \(coverURL)"),
            ])
        )
        return MarkdownDocumentFfi(blocks: blocks, truncated: false, blankLinesBefore: Data())
    }

    private func host(_ root: some View, state: AppState) -> UIViewController {
        UIHostingController(
            rootView: root
                .environment(state)
                .environment(state.toastState)
                .environment(state.navigation)
                .environment(AppAppearanceStore(defaults: IsolatedAccountDefaults.make(), themeApplier: { _ in }))
        )
    }

    // MARK: - Reference Parsing & Extraction

    @Test func parsesValidNoteNeventAndNaddrReferencesAndDeduplicates() throws {
        let note = try #require(NostrPublicEventReference.encodeNote(eventIdHex: Self.sampleEventIDHex))
        let nevent = try #require(
            NostrPublicEventReference.encodeNevent(
                eventIdHex: Self.sampleEventIDHex,
                authorPubkeyHex: Self.sampleAuthorHex,
                kind: 1,
                relays: ["wss://relay.example.com"]
            )
        )
        let naddr = try makeSampleNaddr()

        let parsedNote = try #require(NostrPublicEventReference.parse("nostr:\(note)"))
        let parsedNevent = try #require(NostrPublicEventReference.parse(nevent))
        let parsedNaddr = try #require(NostrPublicEventReference.parse(naddr))

        #expect(parsedNote.isValid)
        #expect(parsedNote.kind == .note)
        #expect(parsedNote.eventIdHex == Self.sampleEventIDHex)
        #expect(parsedNote.authoredReference == "nostr:\(note)")

        #expect(parsedNevent.isValid)
        #expect(parsedNevent.kind == .nevent)
        #expect(parsedNevent.eventIdHex == Self.sampleEventIDHex)
        #expect(parsedNevent.authorPubkeyHex == Self.sampleAuthorHex)
        #expect(parsedNevent.addressKind == 1)
        #expect(parsedNote.stableId == parsedNevent.stableId)

        #expect(parsedNaddr.isValid)
        #expect(parsedNaddr.kind == .naddr)
        #expect(parsedNaddr.identifier == Self.sampleSlug)
        #expect(parsedNaddr.authorPubkeyHex == Self.sampleAuthorHex)
        #expect(parsedNaddr.addressKind == 30_023)
        #expect(parsedNaddr.authoredReference == naddr)

        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .note, bech32: note)),
                    .text(content: " "),
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .nevent, bech32: nevent)),
                    .text(content: " "),
                    .text(content: naddr),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let extracted = NostrPublicEventReference.extract(from: doc, plaintext: "nostr:\(note) \(nevent) \(naddr)")
        #expect(extracted.count == 2)
        #expect(extracted[0].stableId == parsedNote.stableId)
        #expect(extracted[1].stableId == parsedNaddr.stableId)
    }

    @Test func rejectsMalformedReferencesAndIgnoresCodeBlocksAndProfileMentions() throws {
        let npub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: Self.sampleAuthorHex))
        let note = try #require(NostrPublicEventReference.encodeNote(eventIdHex: Self.sampleEventIDHex))
        let malformed = "nostr:note1qqqqqqinvalidchecksum"

        let doc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: "nostr:\(note)"),
                .paragraph(inlines: [
                    .nostrMention(entity: MarkdownNostrEntityFfi(hrp: .npub, bech32: npub)),
                    .text(content: " check "),
                    .code(content: "nostr:\(note)"),
                    .text(content: " and \(malformed) and note1: buy milk"),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let extracted = NostrPublicEventReference.extract(from: doc)
        #expect(extracted.count == 1)
        #expect(extracted[0].isValid == false)
        #expect(extracted[0].authoredReference == malformed)

        // Malformed checksum on otherwise note1-shaped string must not validate.
        var tampered = note
        let replacement: Character = tampered.last == "q" ? "p" : "q"
        tampered.removeLast()
        tampered.append(replacement)
        let invalidRef = try #require(NostrPublicEventReference.parse("nostr:\(tampered)", allowInvalid: true))
        #expect(invalidRef.isValid == false)
        #expect(NostrPublicEventReference.parse(tampered, allowInvalid: false) == nil)
    }

    @Test func respectsPreviewGatesAndKeepsMarkdownImagesOutOfWebPreviews() throws {
        let naddr = try makeSampleNaddr()
        let bareBech32 = String(naddr.dropFirst("nostr:".count))
        let imageDoc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .naddr, bech32: bareBech32)),
                    .text(content: " "),
                    .image(
                        dest: "https://cdn.example.com/inline.png",
                        title: nil,
                        alt: [.text(content: "Inline image")],
                        classification: .web
                    ),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        #expect(
            MessageBubble.resolvedNostrEventReferences(
                document: imageDoc,
                allowsLinkPreviews: true,
                showsLinkPreviews: true,
                hasDebugStyle: false
            ).count == 1
        )
        #expect(
            MessageBubble.resolvedNostrEventReferences(
                document: imageDoc,
                allowsLinkPreviews: false,
                showsLinkPreviews: true,
                hasDebugStyle: false
            ).isEmpty
        )
        #expect(
            MessageBubble.resolvedNostrEventReferences(
                document: imageDoc,
                allowsLinkPreviews: true,
                showsLinkPreviews: false,
                hasDebugStyle: false
            ).isEmpty
        )
        #expect(
            MessageBubble.resolvedNostrEventReferences(
                document: imageDoc,
                allowsLinkPreviews: true,
                showsLinkPreviews: true,
                hasDebugStyle: true
            ).isEmpty
        )

        let displayBlocks = try #require(MarkdownMessageBuilder.displayBlocks(for: imageDoc))
        #expect(LinkPreviewMetadata.previewURL(in: displayBlocks) == nil)
    }

    // MARK: - Event Decoding & Inline Reader Document

    @Test func decodesVerifiedNip23ArticleAndValidatesPublishedAtAndCoverImage() throws {
        let json = try makeEventJSON(
            createdAt: 1_767_225_600,
            kind: 30_023,
            tags: [
                ["d", Self.sampleSlug],
                ["title", "White Noise in 2026, in your words"],
                ["summary", "Community reflections and eight charts."],
                ["published_at", "1767200000"],
                ["image", "https://cdn.example.com/cover.png"],
            ],
            content: "Hello ![chart](https://cdn.example.com/1.png) world."
        )
        let preview = PublicEventPreviewFfi(
            reference: try makeSampleNaddr(),
            state: .present,
            eventJson: json,
            fetchedAt: 1_767_225_700,
            shareReference: nil
        )

        let state = NostrPublicEventCardModel.state(from: preview)
        guard case .loaded(let model) = state else {
            Issue.record("Expected loaded model, got \(state)")
            return
        }
        #expect(model.cardKind == .article)
        #expect(model.title == "White Noise in 2026, in your words")
        #expect(model.summary == "Community reflections and eight charts.")
        #expect(model.publishedAt == 1_767_200_000)
        #expect(model.displayEpochSeconds == 1_767_200_000)
        #expect(model.coverImageURL == URL(string: "https://cdn.example.com/cover.png"))

        // Millisecond published_at exceeds created_at + 24h skew and falls back to created_at.
        let skewedJSON = try makeEventJSON(
            createdAt: 1_767_225_600,
            kind: 30_023,
            tags: [
                ["title", "Skewed"],
                ["published_at", "1767225600000"],
                ["image", "http://127.0.0.1/unsafe.png"],
            ],
            content: "Body"
        )
        let skewed = try #require(NostrPublicEvent.decode(from: skewedJSON))
        let skewedModel = NostrPublicEventCardModel.from(event: skewed)
        #expect(skewedModel.publishedAt == nil)
        #expect(skewedModel.displayEpochSeconds == 1_767_225_600)
        #expect(skewedModel.coverImageURL == nil)
    }

    @Test func buildsInlineReaderDocumentWithSeparateCoverAndEightInterleavedImages() throws {
        let coverURL = "https://cdn.example.com/cover.png"
        let bodyImageURLs = (1...8).map { "https://cdn.example.com/inline-\($0).png" }
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [
                ["d", Self.sampleSlug],
                ["title", "White Noise in 2026, in your words"],
                ["image", coverURL],
            ],
            content: "Fallback body"
        )
        let event = try #require(NostrPublicEvent.decode(from: json))
        let card = NostrPublicEventCardModel.from(event: event)
        let markdown = makeArticleDocumentWithEightInlineImages(coverURL: coverURL, bodyImageURLs: bodyImageURLs)

        let readerDoc = NostrEventReaderDocument.build(for: card, document: markdown)

        // 1 separate cover image + 8 interleaved inline images = 9 total.
        #expect(readerDoc.imageItems.count == 9)
        #expect(readerDoc.imageItems.first?.isCover == true)
        #expect(readerDoc.imageItems.first?.url == URL(string: coverURL))
        #expect(readerDoc.imageItems.dropFirst().map(\.url.absoluteString) == bodyImageURLs)

        // Verify exact interleaving: cover, [opening + section 1 prose, inline 1],
        // [section 2 prose, inline 2] ... [section 8 prose, inline 8], closing prose.
        #expect(readerDoc.items.count == 18)
        if case .image(let firstImage) = readerDoc.items[0] {
            #expect(firstImage.isCover)
        } else {
            Issue.record("Expected separate cover image first")
        }
        for index in 0..<8 {
            let proseIndex = 1 + index * 2
            let imageIndex = 2 + index * 2
            if case .markdown(_, let blocks) = readerDoc.items[proseIndex] {
                #expect(blocks.flatMap(\.textFields).joined().contains("Section \(index + 1) prose."))
            } else {
                Issue.record("Expected prose block before inline image \(index + 1)")
            }
            if case .image(let item) = readerDoc.items[imageIndex] {
                #expect(item.url.absoluteString == bodyImageURLs[index])
                #expect(item.altText == "Diagram \(index + 1)")
                #expect(item.isCover == false)
            } else {
                Issue.record("Expected inline image \(index + 1) at its authored position")
            }
        }
        if case .markdown(_, let closingBlocks) = readerDoc.items[17] {
            #expect(closingBlocks.flatMap(\.textFields).joined().contains("Closing thoughts"))
        } else {
            Issue.record("Expected closing prose block after the eighth inline image")
        }

        // Mid-paragraph inline image splits prose in place around the image.
        let midParagraphDoc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .text(content: "Lead-in sentence. "),
                    .image(
                        dest: "https://cdn.example.com/mid.png",
                        title: nil,
                        alt: [.text(content: "Mid chart")],
                        classification: .web
                    ),
                    .text(content: " Follow-up sentence."),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let cardNoCover = NostrPublicEventCardModel.from(
            event: try #require(NostrPublicEvent.decode(from: try makeEventJSON(kind: 30_023, tags: [], content: "")))
        )
        let splitDoc = NostrEventReaderDocument.build(for: cardNoCover, document: midParagraphDoc)
        #expect(splitDoc.items.count == 3)
        if case .markdown(_, let beforeBlocks) = splitDoc.items[0],
           case .image(let middleImage) = splitDoc.items[1],
           case .markdown(_, let afterBlocks) = splitDoc.items[2] {
            #expect(beforeBlocks.flatMap(\.textFields).joined().contains("Lead-in sentence."))
            #expect(middleImage.url == URL(string: "https://cdn.example.com/mid.png"))
            #expect(middleImage.altText == "Mid chart")
            #expect(afterBlocks.flatMap(\.textFields).joined().contains("Follow-up sentence."))
        } else {
            Issue.record("Expected mid-paragraph image to split prose around its authored position")
        }

        // Ordinary web link verdict preserved; unsafe local image URL excluded from imageItems.
        let reportURL = try #require(URL(string: "https://example.com/report"))
        #expect(readerDoc.linkVerdicts[reportURL] != nil)
        #expect(!readerDoc.imageItems.contains { $0.url.absoluteString.contains("127.0.0.1") })

        // Cover URL duplicated inside body appears only once (not duplicated at top).
        let duplicateCoverMarkdown = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .image(dest: coverURL, title: nil, alt: [.text(content: "Hero")], classification: .web),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let dedupedDoc = NostrEventReaderDocument.build(for: card, document: duplicateCoverMarkdown)
        #expect(dedupedDoc.imageItems.count == 1)
        #expect(dedupedDoc.imageItems[0].url == URL(string: coverURL))
    }

    // MARK: - Store Caching, Retry, Account Isolation & Cancellation

    @Test func storeReadsCacheFirstDeduplicatesResolvesStatesAndRecoversOnRetry() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [["title", "Cached Article"]],
            content: "Cached body"
        )

        let remoteCalls = Mutex(0)
        let shouldFailRemote = Mutex(true)
        let cacheStore = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { ref in
                    PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 100)
                }
            },
            resolveRemote: { _, ref in
                remoteCalls.withLock { $0 += 1 }
                return PublicEventPreviewFfi(reference: ref, state: .missing, eventJson: nil, fetchedAt: nil)
            }
        )

        cacheStore.resolveIfNeeded(
            references: [reference, reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await eventually {
            if case .loaded(let model) = cacheStore.state(for: reference, accountScope: "account-a") {
                return model.title == "Cached Article"
            }
            return false
        }
        #expect(remoteCalls.withLock { $0 } == 0)

        // Offline failure -> Retry succeeds -> subsequent failed refresh preserves loaded content.
        let retryRemoteCalls = Mutex(0)
        let retryStore = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .missing, eventJson: nil, fetchedAt: nil) }
            },
            resolveRemote: { _, ref in
                retryRemoteCalls.withLock { $0 += 1 }
                if shouldFailRemote.withLock({ $0 }) {
                    throw URLError(.notConnectedToInternet)
                }
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 200)
            }
        )

        retryStore.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await eventually {
            retryStore.state(for: reference, accountScope: "account-a") == .failed
        }
        #expect(retryRemoteCalls.withLock { $0 } == 1)

        shouldFailRemote.withLock { $0 = false }
        retryStore.retry(
            reference: reference,
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await eventually {
            if case .loaded(let model) = retryStore.state(for: reference, accountScope: "account-a") {
                return model.title == "Cached Article"
            }
            return false
        }

        shouldFailRemote.withLock { $0 = true }
        retryStore.retry(
            reference: reference,
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await eventually {
            retryRemoteCalls.withLock { $0 } == 3
        }
        if case .loaded(let model) = retryStore.state(for: reference, accountScope: "account-a") {
            #expect(model.title == "Cached Article")
        } else {
            Issue.record("Failed refresh must keep previously loaded card")
        }

        // Deleted and invalid states map accurately without touching network.
        #expect(
            NostrPublicEventCardModel.state(
                from: PublicEventPreviewFfi(reference: naddr, state: .deleted, eventJson: nil, fetchedAt: nil)
            ) == .deleted
        )
        #expect(
            NostrPublicEventCardModel.state(
                from: PublicEventPreviewFfi(reference: naddr, state: .unsupported, eventJson: nil, fetchedAt: nil)
            ) == .invalid
        )
    }

    @Test func storeIsolatesAccountsAndDropsLateCompletionsAfterSwitchOrClear() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let jsonA = try makeEventJSON(kind: 30_023, tags: [["title", "Account A Post"]], content: "Body A")

        let entered = TestLatch()
        let release = TestLatch()

        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .missing, eventJson: nil, fetchedAt: nil) }
            },
            resolveRemote: { _, ref in
                entered.signal()
                try await release.wait()
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: jsonA, fetchedAt: 300)
            }
        )

        store.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await entered.wait()

        // Switch / clear account before remote fetch completes.
        store.clearAll()
        release.signal()
        await Task.yield()

        #expect(store.state(for: reference, accountScope: "account-a") == .loading)
        #expect(store.state(for: reference, accountScope: "account-b") == .loading)
    }

    @Test func readerImageSessionRequiresConsentDeduplicatesCachesPerAccountAndCancelsOnInvalidate() async throws {
        let url1 = try #require(URL(string: "https://cdn.example.com/one.png"))
        let url2 = try #require(URL(string: "https://cdn.example.com/two.png"))
        let item1 = NostrReaderImageItem(id: "img-1", url: url1, altText: "First", isCover: false)
        let item1Duplicate = NostrReaderImageItem(id: "img-1-dup", url: url1, altText: "Dup", isCover: false)
        let item2 = NostrReaderImageItem(id: "img-2", url: url2, altText: "Second", isCover: false)

        let cache = NostrReaderImageCache()
        let fetchCount = Mutex(0)
        let enteredSecond = TestLatch()
        let releaseSecond = TestLatch()

        let pngData = Self.validPNGData
        let session = NostrReaderImageSession(
            accountScope: "account-a",
            cache: cache,
            fetchImage: { url in
                fetchCount.withLock { $0 += 1 }
                if url == url2 {
                    enteredSecond.signal()
                    try await releaseSecond.wait()
                }
                return pngData
            }
        )

        // Before consent, loadIfNeeded must trigger zero downloads.
        session.loadIfNeeded(item1)
        #expect(fetchCount.withLock { $0 } == 0)
        #expect(session.state(for: item1) == .idle)

        // Grant consent once; duplicate items referencing the same URL share one fetch.
        session.grantConsent()
        session.loadIfNeeded(item1)
        session.loadIfNeeded(item1Duplicate)
        try await eventually {
            if case .loaded = session.state(for: item1),
               case .loaded = session.state(for: item1Duplicate) {
                return true
            }
            return false
        }
        #expect(fetchCount.withLock { $0 } == 1)

        // Account isolation on cache: Account B does not see Account A's cached image.
        #expect(cache.image(for: url1, accountScope: "account-a") != nil)
        #expect(cache.image(for: url1, accountScope: "account-b") == nil)

        // In-flight load cancelled on invalidate drops late completion.
        session.loadIfNeeded(item2)
        try await enteredSecond.wait()
        session.invalidate()
        releaseSecond.signal()
        await Task.yield()

        if case .loaded = session.state(for: item2) {
            Issue.record("Invalidated reader session must drop late image completion")
        }
    }

    // MARK: - End-to-End Hosted UI Tests

    @Test func endToEndMultiImageArticleCardOpensReaderAndLoadsImagesAfterSingleTap() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let coverURL = "https://cdn.example.com/cover.png"
        let bodyImageURLs = (1...8).map { "https://cdn.example.com/inline-\($0).png" }
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [
                ["d", Self.sampleSlug],
                ["title", "White Noise in 2026, in your words"],
                ["summary", "Eight diagrams interleaved with prose."],
                ["image", coverURL],
            ],
            content: "Full article body"
        )
        let articleMarkdown = makeArticleDocumentWithEightInlineImages(coverURL: coverURL, bodyImageURLs: bodyImageURLs)
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: json, fetchedAt: 500) }
            },
            resolveRemote: { _, ref in
                PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
            }
        )
        let fetchCount = Mutex(0)
        let isolatedCache = NostrReaderImageCache()
        let pngData = Self.validPNGData
        let imageSession = NostrReaderImageSession(
            accountScope: "account-a",
            cache: isolatedCache,
            fetchImage: { _ in
                fetchCount.withLock { $0 += 1 }
                return pngData
            }
        )

        let state = AppState.test()
        state.accountStore.accounts = [
            AccountSummaryFfi(
                label: "alice",
                accountIdHex: Self.sampleAuthorHex,
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            ),
        ]
        state.activeAccountRef = "alice"

        struct Harness: View {
            let reference: NostrPublicEventReference
            let store: NostrPublicEventStore
            let markdown: MarkdownDocumentFfi
            let imageSession: NostrReaderImageSession
            @State private var presented: NostrPresentedEvent?

            var body: some View {
                VStack {
                    NostrEventPreviewCardsSection(
                        references: [reference],
                        isFromMe: false,
                        storeOverride: store,
                        authorDisplayNameOverride: { _ in "Alice" },
                        onOpenEvent: { presented = $0 }
                    )
                }
                .padding()
                .sheet(item: $presented) { event in
                    NostrEventReaderView(
                        reference: event.reference,
                        card: event.card,
                        accountScope: event.accountScope,
                        runtimeGeneration: event.runtimeGeneration,
                        preparsedDocument: markdown,
                        imageSessionOverride: imageSession,
                        authorDisplayNameOverride: { _ in "Alice" }
                    )
                }
            }
        }

        let controller = host(
            Harness(reference: reference, store: store, markdown: articleMarkdown, imageSession: imageSession),
            state: state
        )

        try await withHostedWindow(controller) { window in
            // Copy button copies complete original reference.
            try await press(L10n.string("Copy reference"), in: window)
            #expect(UIPasteboard.general.string == naddr)

            // Full-card tap opens the native reader sheet.
            let cardLabel = "\(L10n.string("Nostr Article")), White Noise in 2026, in your words, Alice"
            try await press(cardLabel, in: window)

            try await eventually {
                guard let presentedView = window.rootViewController?.presentedViewController?.view else {
                    return false
                }
                presentedView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Load images"), in: presentedView) != nil
            }

            // Zero premature downloads before tapping "Load images".
            #expect(fetchCount.withLock { $0 } == 0)

            let presentedView = try #require(window.rootViewController?.presentedViewController?.view)
            let loadButton = try #require(accessibilityElement(labeled: L10n.string("Load images"), in: presentedView))
            #expect(loadButton.accessibilityActivate() == true)

            // After single tap, banner disappears and visible images load automatically without per-image clicks.
            try await eventually {
                presentedView.layoutIfNeeded()
                return fetchCount.withLock { $0 } >= 1
                    && accessibilityElement(labeled: L10n.string("Load images"), in: presentedView) == nil
                    && accessibilityElement(labeled: L10n.string("View image"), in: presentedView) == nil
            }

            // Loaded image opens fullscreen directly on tap with NO second "View image" button.
            try await eventually {
                presentedView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Image"), in: presentedView) != nil
            }
            let coverImageButton = try #require(accessibilityElement(labeled: L10n.string("Image"), in: presentedView))
            #expect(coverImageButton.accessibilityActivate() == true)

            try await eventually {
                guard let fullscreenView = window.rootViewController?.presentedViewController?.presentedViewController?.view else {
                    return false
                }
                fullscreenView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Close"), in: fullscreenView) != nil
            }
        }
    }

    @Test func endToEndSingleImageArticleLosesViewImageButtonAfterLoading() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imageURL = "https://cdn.example.com/single-figure.png"
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [["d", Self.sampleSlug], ["title", "Single Figure Essay"]],
            content: "Intro text\n\n![Figure One](\(imageURL))\n\nOutro text."
        )
        let event = try #require(NostrPublicEvent.decode(from: json))
        let card = NostrPublicEventCardModel.from(event: event)
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [.text(content: "Intro text")]),
                .paragraph(inlines: [
                    .image(dest: imageURL, title: nil, alt: [.text(content: "Figure One")], classification: .web),
                ]),
                .paragraph(inlines: [.text(content: "Outro text.")]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let fetchCount = Mutex(0)
        let pngData = Self.validPNGData
        let imageSession = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { _ in
                fetchCount.withLock { $0 += 1 }
                return pngData
            }
        )
        let state = AppState.test()
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            runtimeGeneration: state.runtimeGeneration,
            preparsedDocument: doc,
            imageSessionOverride: imageSession,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        try await withHostedWindow(host(reader, state: state)) { window in
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("View image"), in: window) != nil
            }
            #expect(fetchCount.withLock { $0 } == 0)

            try await press(L10n.string("View image"), in: window)

            // Once loaded, the "View image" button disappears completely and the loaded image itself is tappable.
            try await eventually {
                window.layoutIfNeeded()
                return fetchCount.withLock { $0 } == 1
                    && accessibilityElement(labeled: L10n.string("View image"), in: window) == nil
                    && accessibilityElement(labeled: "Figure One", in: window) != nil
            }

            try await press("Figure One", in: window)
            try await eventually {
                guard let fullscreenView = window.rootViewController?.presentedViewController?.view else {
                    return false
                }
                fullscreenView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Close"), in: fullscreenView) != nil
                    && accessibilityElement(labeled: L10n.string("View image"), in: fullscreenView) == nil
            }
        }
    }

    @Test func endToEndFailedImageOffersRetryAndRecovers() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imageURL = "https://cdn.example.com/retry-figure.png"
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [["d", Self.sampleSlug], ["title", "Offline Retry Essay"]],
            content: "Body"
        )
        let event = try #require(NostrPublicEvent.decode(from: json))
        let card = NostrPublicEventCardModel.from(event: event)
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .image(dest: imageURL, title: nil, alt: [.text(content: "Retry Figure")], classification: .web),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let attempts = Mutex(0)
        let pngData = Self.validPNGData
        let imageSession = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { _ in
                let count = attempts.withLock { current -> Int in
                    current += 1
                    return current
                }
                if count == 1 {
                    throw URLError(.notConnectedToInternet)
                }
                return pngData
            }
        )
        let state = AppState.test()
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            runtimeGeneration: state.runtimeGeneration,
            preparsedDocument: doc,
            imageSessionOverride: imageSession,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        try await withHostedWindow(host(reader, state: state)) { window in
            try await press(L10n.string("View image"), in: window)

            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Retry"), in: window) != nil
            }
            #expect(attempts.withLock { $0 } == 1)

            try await press(L10n.string("Retry"), in: window)

            try await eventually {
                window.layoutIfNeeded()
                return attempts.withLock { $0 } == 2
                    && accessibilityElement(labeled: L10n.string("Retry"), in: window) == nil
                    && accessibilityElement(labeled: "Retry Figure", in: window) != nil
            }
        }
    }

    @Test func cardsAndReaderRenderInLightDarkAndAccessibilityDynamicType() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [["d", Self.sampleSlug], ["title", "Accessible Article"]],
            content: "Accessible body text."
        )
        let event = try #require(NostrPublicEvent.decode(from: json))
        let card = NostrPublicEventCardModel.from(event: event)
        let state = AppState.test()

        for style in [UIUserInterfaceStyle.light, UIUserInterfaceStyle.dark] {
            let view = NostrEventPreviewCard(
                reference: reference,
                state: .loaded(card),
                isFromMe: false,
                authorDisplayName: { _ in "Alice" },
                onOpen: { _ in },
                onRetry: {}
            )
            .environment(\.dynamicTypeSize, .accessibility3)
            .padding()

            try await withHostedWindow(host(view, state: state), style: style) { window in
                let label = "\(L10n.string("Nostr Article")), Accessible Article, Alice"
                try await eventually {
                    window.layoutIfNeeded()
                    guard let element = accessibilityElement(labeled: label, in: window) else { return false }
                    return element.accessibilityFrame.height >= 44 && element.accessibilityFrame.width > 0
                }
            }
        }
    }

    @Test func realMarmotMarkdownRoundTripExtractsReferencesAndInterleavesArticleImages() async throws {
        try await withTestClient { client in
            let naddr = try makeSampleNaddr()
            let chatDoc = await client.parseMarkdown(text: "Read this article: \(naddr)")
            let extracted = NostrPublicEventReference.extract(from: chatDoc, plaintext: "Read this article: \(naddr)")
            #expect(extracted.count == 1)
            #expect(extracted[0].isValid)
            #expect(extracted[0].authoredReference == naddr)
            #expect(extracted[0].identifier == Self.sampleSlug)

            let articleMarkdown = """
            Intro paragraph with [project site](https://example.com/project).

            ![Chart One](https://cdn.example.com/chart-1.png)

            Middle paragraph.

            ![Chart Two](https://cdn.example.com/chart-2.png)

            Closing paragraph.
            """
            let parsedArticle = await client.parseMarkdown(text: articleMarkdown)
            let json = try makeEventJSON(
                kind: 30_023,
                tags: [
                    ["d", Self.sampleSlug],
                    ["title", "Real Parser Article"],
                    ["image", "https://cdn.example.com/header-cover.png"],
                ],
                content: articleMarkdown
            )
            let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
            let readerDoc = NostrEventReaderDocument.build(for: card, document: parsedArticle)

            #expect(readerDoc.imageItems.map(\.url.absoluteString) == [
                "https://cdn.example.com/header-cover.png",
                "https://cdn.example.com/chart-1.png",
                "https://cdn.example.com/chart-2.png",
            ])
            #expect(readerDoc.items.count == 6)
            #expect(readerDoc.linkVerdicts[try #require(URL(string: "https://example.com/project"))] != nil)
        }
    }
}
