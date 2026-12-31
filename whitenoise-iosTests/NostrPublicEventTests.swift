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
            if case .markdown(_, let blocks, _, _) = readerDoc.items[proseIndex] {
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
        if case .markdown(_, let closingBlocks, _, _) = readerDoc.items[17] {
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
        if case .markdown(_, let beforeBlocks, _, _) = splitDoc.items[0],
           case .image(let middleImage) = splitDoc.items[1],
           case .markdown(_, let afterBlocks, _, _) = splitDoc.items[2] {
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
            client: nil,
            allowNetwork: false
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

        // Switch / clear account before remote fetch completes, then drain deterministically.
        store.clearAll()
        release.signal()
        try await drainWithTimeout { await store.drainInFlightTasks() }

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

        // In-flight load cancelled on invalidate drops late completion (drained deterministically).
        session.loadIfNeeded(item2)
        try await enteredSecond.wait()
        session.invalidate()
        releaseSecond.signal()
        try await drainWithTimeout { await session.drainInFlightTasks() }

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

        let retryLabel = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Retry Figure")
        try await withHostedWindow(host(reader, state: state)) { window in
            try await press(L10n.string("View image"), in: window)

            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: retryLabel, in: window) != nil
                    && accessibilityElement(labeled: "Retry Figure", in: window) != nil
            }
            #expect(attempts.withLock { $0 } == 1)

            try await press(retryLabel, in: window)

            try await eventually {
                window.layoutIfNeeded()
                return attempts.withLock { $0 } == 2
                    && accessibilityElement(labeled: retryLabel, in: window) == nil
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

    @Test(.marmotRuntimeConcurrencyLimit)
    func realMarmotMarkdownRoundTripExtractsReferencesAndInterleavesArticleImages() async throws {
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

    // MARK: - Review Remediation Regressions

    @Test func oversizedMarkdownTableWithEmptyCellsRespectsScanBudget() throws {
        let trailingNote = try #require(NostrPublicEventReference.encodeNote(eventIdHex: Self.sampleEventIDHex))
        let emptyCell = MarkdownTableCellFfi(inlines: [])
        let hugeHeader = Array(repeating: emptyCell, count: 50_000)
        let docWithHugeHeader = MarkdownDocumentFfi(
            blocks: [
                .table(alignments: [], header: hugeHeader, rows: []),
                .paragraph(inlines: [.nostrUri(entity: MarkdownNostrEntityFfi(hrp: .note, bech32: trailingNote))]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        #expect(NostrPublicEventReference.extract(from: docWithHugeHeader).isEmpty)

        let emptyRows: [[MarkdownTableCellFfi]] = Array(repeating: [], count: 5_000)
        let docWithManyEmptyRows = MarkdownDocumentFfi(
            blocks: [
                .table(alignments: [], header: [], rows: emptyRows),
                .paragraph(inlines: [.nostrUri(entity: MarkdownNostrEntityFfi(hrp: .note, bech32: trailingNote))]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        #expect(NostrPublicEventReference.extract(from: docWithManyEmptyRows).isEmpty)

        let emptyListItems = Array(repeating: MarkdownListItemFfi(blocks: [], checked: nil), count: 5_000)
        let docWithEmptyListItems = MarkdownDocumentFfi(
            blocks: [
                .listBlock(kind: .bullet(marker: "-"), tight: true, items: emptyListItems),
                .paragraph(inlines: [.nostrUri(entity: MarkdownNostrEntityFfi(hrp: .note, bech32: trailingNote))]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        #expect(NostrPublicEventReference.extract(from: docWithEmptyListItems).isEmpty)
    }

    @Test func sourceOrderMergesBareAndExplicitReferencesBeforeApplyingLimit() throws {
        let bareFirst = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: String(repeating: "a", count: 64))
        )
        let explicitSecond = "nostr:" + (try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: String(repeating: "b", count: 64))
        ))
        let explicitThird = "nostr:" + (try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: String(repeating: "c", count: 64))
        ))
        let explicitFourth = "nostr:" + (try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: String(repeating: "d", count: 64))
        ))

        let emptyDoc = MarkdownDocumentFfi(blocks: [], truncated: false, blankLinesBefore: Data())
        let plaintext = "\(bareFirst) \(explicitSecond) \(explicitThird) \(explicitFourth)"

        let extracted = NostrPublicEventReference.extract(from: emptyDoc, plaintext: plaintext, limit: 3)
        #expect(extracted.count == 3)
        #expect(extracted[0].authoredReference == bareFirst)
        #expect(extracted[1].authoredReference == explicitSecond)
        #expect(extracted[2].authoredReference == explicitThird)
    }

    @Test func preservesListAndQuoteStructureAndPromotesNestedContainerImages() throws {
        let linkedImgURL = "https://cdn.example.com/linked.png"
        let emphImgURL = "https://cdn.example.com/emph.png"
        let headingImgURL = "https://cdn.example.com/heading.png"
        let quoteImgURL = "https://cdn.example.com/quote.png"
        let orderedImgURL = "https://cdn.example.com/ordered.png"
        let taskImgURL = "https://cdn.example.com/task.png"
        let detailsImgURL = "https://cdn.example.com/details.png"
        let tableImgURL = "https://cdn.example.com/table.png"

        let doc = MarkdownDocumentFfi(
            blocks: [
                .heading(level: 2, inlines: [
                    .text(content: "Header "),
                    .image(dest: headingImgURL, title: nil, alt: [.text(content: "Heading Img")], classification: .web),
                ]),
                .paragraph(inlines: [
                    .link(
                        dest: "https://example.com/linked-page",
                        title: nil,
                        children: [
                            .image(dest: linkedImgURL, title: nil, alt: [.text(content: "Linked Chart")], classification: .web),
                        ],
                        classification: .web,
                        verdict: .external(
                            url: "https://example.com/linked-page",
                            displayHost: MarkdownLinkDisplayHostFfi(ascii: "example.com", unicode: "example.com"),
                            confirmationReasons: []
                        )
                    ),
                    .text(content: " "),
                    .emph(children: [
                        .text(content: "Before "),
                        .image(dest: emphImgURL, title: nil, alt: [.text(content: "Emph Img")], classification: .web),
                        .text(content: " after"),
                    ]),
                ]),
                .blockQuote(
                    blocks: [
                        .paragraph(inlines: [
                            .text(content: "Quoted lead "),
                            .image(dest: quoteImgURL, title: nil, alt: [.text(content: "Quote Img")], classification: .web),
                        ]),
                    ],
                    blankLinesBefore: Data()
                ),
                .listBlock(
                    kind: .ordered(start: 1, delimiter: "."),
                    tight: true,
                    items: [
                        MarkdownListItemFfi(blocks: [.paragraph(inlines: [.text(content: "Step one")])], checked: nil),
                        MarkdownListItemFfi(blocks: [
                            .paragraph(inlines: [
                                .text(content: "Step two "),
                                .image(dest: orderedImgURL, title: nil, alt: [.text(content: "Ordered Img")], classification: .web),
                            ]),
                        ], checked: nil),
                        MarkdownListItemFfi(blocks: [.paragraph(inlines: [.text(content: "Step three")])], checked: nil),
                    ]
                ),
                .listBlock(
                    kind: .bullet(marker: "-"),
                    tight: true,
                    items: [
                        MarkdownListItemFfi(blocks: [.paragraph(inlines: [.text(content: "Done task")])], checked: true),
                        MarkdownListItemFfi(blocks: [
                            .paragraph(inlines: [
                                .image(dest: taskImgURL, title: nil, alt: [.text(content: "Task Img")], classification: .web),
                            ]),
                        ], checked: false),
                        MarkdownListItemFfi(blocks: [.paragraph(inlines: [.text(content: "Second done")])], checked: true),
                    ]
                ),
                .details(
                    summary: [.text(content: "More details")],
                    open: false,
                    body: [
                        .paragraph(inlines: [
                            .image(dest: detailsImgURL, title: nil, alt: [.text(content: "Details Img")], classification: .web),
                        ]),
                    ],
                    blankLinesBefore: Data()
                ),
                .table(
                    alignments: [.none],
                    header: [MarkdownTableCellFfi(inlines: [.text(content: "Col")])],
                    rows: [[
                        MarkdownTableCellFfi(inlines: [
                            .image(dest: tableImgURL, title: nil, alt: [.text(content: "Table Img")], classification: .web),
                        ]),
                    ]]
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let card = NostrPublicEventCardModel.from(
            event: try #require(NostrPublicEvent.decode(from: try makeEventJSON(kind: 30_023, tags: [], content: "")))
        )
        let built = NostrEventReaderDocument.build(for: card, document: doc)

        #expect(built.imageItems.map(\.url.absoluteString) == [
            headingImgURL,
            linkedImgURL,
            emphImgURL,
            quoteImgURL,
            orderedImgURL,
            taskImgURL,
            detailsImgURL,
            tableImgURL,
        ])

        // Linked image preserves its link destination & link verdict.
        let linkedItem = try #require(built.imageItems.first { $0.url.absoluteString == linkedImgURL })
        #expect(linkedItem.linkURL == URL(string: "https://example.com/linked-page"))
        #expect(built.linkVerdicts[try #require(URL(string: "https://example.com/linked-page"))] != nil)

        // Block-quote image retains quote container metadata.
        let quoteItem = try #require(built.imageItems.first { $0.url.absoluteString == quoteImgURL })
        #expect(quoteItem.container == NostrReaderImageContainer(quoteDepth: 1))

        // Ordered list retains continuous markers 1., 2., 3. across the image item.
        let listMarkers: [MarkdownDisplayListItem.Marker] = built.items.flatMap { item -> [MarkdownDisplayListItem.Marker] in
            switch item {
            case .markdown(_, let blocks, _, _):
                return blocks.flatMap { block -> [MarkdownDisplayListItem.Marker] in
                    if case .list(let items, _) = block {
                        return items.map(\.marker)
                    }
                    return []
                }
            case .image(let imageItem):
                if let marker = imageItem.container.listMarker {
                    return [marker]
                }
                return []
            case .plainText:
                return []
            }
        }
        #expect(listMarkers == [
            .ordered(label: "1."),
            .ordered(label: "2."),
            .ordered(label: "3."),
            .task(done: true),
            .task(done: false),
            .task(done: true),
        ])
    }

    @Test func storeRevalidatesCachedArticlesThroughMdkAndPreservesContentOnFailedRefresh() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let revision1 = try makeEventJSON(kind: 30_023, tags: [["title", "Revision 1"]], content: "V1")
        let revision2 = try makeEventJSON(kind: 30_023, tags: [["title", "Revision 2"]], content: "V2")
        let revision3 = try makeEventJSON(kind: 30_023, tags: [["title", "Revision 3"]], content: "V3")

        let currentDate = Mutex(Date(timeIntervalSince1970: 1_000_000))
        let remoteCalls = Mutex(0)
        let remoteEntered = TestLatch()
        let remoteRelease = TestLatch()

        let store = NostrPublicEventStore(
            revalidationInterval: 30 * 60,
            now: { currentDate.withLock { $0 } },
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: revision1, fetchedAt: 100) }
            },
            resolveRemote: { _, ref in
                let call = remoteCalls.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    remoteEntered.signal()
                    try await remoteRelease.wait()
                    return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: revision2, fetchedAt: 200)
                }
                if call == 2 {
                    throw URLError(.notConnectedToInternet)
                }
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: revision3, fetchedAt: 300)
            }
        )

        store.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil,
            allowNetwork: true
        )

        // Cached Revision 1 is published immediately while remote revalidation runs.
        try await remoteEntered.wait()
        if case .loaded(let cachedModel) = store.state(for: reference, accountScope: "account-a") {
            #expect(cachedModel.title == "Revision 1")
        } else {
            Issue.record("Expected cached Revision 1 to display before remote revalidation completes")
        }

        // Release revalidation -> Revision 2 replaces Revision 1.
        remoteRelease.signal()
        try await eventually {
            if case .loaded(let updated) = store.state(for: reference, accountScope: "account-a") {
                return updated.title == "Revision 2"
            }
            return false
        }
        #expect(remoteCalls.withLock { $0 } == 1)

        // Advancing past the 30-minute revalidation interval re-asks MDK; failure keeps Revision 2.
        currentDate.withLock { $0 = $0.addingTimeInterval(31 * 60) }
        store.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil,
            allowNetwork: true
        )
        try await drainWithTimeout { await store.drainInFlightTasks() }
        #expect(remoteCalls.withLock { $0 } == 2)
        if case .loaded(let preserved) = store.state(for: reference, accountScope: "account-a") {
            #expect(preserved.title == "Revision 2")
        } else {
            Issue.record("Failed revalidation must keep Revision 2 visible")
        }

        // Next revalidation succeeds and surfaces Revision 3.
        store.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil,
            allowNetwork: true
        )
        try await eventually {
            if case .loaded(let updated) = store.state(for: reference, accountScope: "account-a") {
                return updated.title == "Revision 3"
            }
            return false
        }
        #expect(remoteCalls.withLock { $0 } == 3)
    }

    @Test func storeFencesAsyncResolverWorkAgainstRuntimeGenerationChanges() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let gen1JSON = try makeEventJSON(kind: 30_023, tags: [["title", "Gen 1 Stale"]], content: "Old")
        let gen2JSON = try makeEventJSON(kind: 30_023, tags: [["title", "Gen 2 Fresh"]], content: "New")

        let gen1Entered = TestLatch()
        let gen1Release = TestLatch()
        let callCount = Mutex(0)

        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .missing, eventJson: nil, fetchedAt: nil) }
            },
            resolveRemote: { _, ref in
                let call = callCount.withLock { count -> Int in
                    count += 1
                    return count
                }
                if call == 1 {
                    gen1Entered.signal()
                    try await gen1Release.wait()
                    return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: gen1JSON, fetchedAt: 100)
                }
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: gen2JSON, fetchedAt: 200)
            }
        )

        store.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await gen1Entered.wait()

        // Runtime generation advances to 2 while generation 1 is still pending.
        store.resolveIfNeeded(
            references: [reference],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 2,
            client: nil
        )
        try await eventually {
            if case .loaded(let model) = store.state(for: reference, accountScope: "account-a") {
                return model.title == "Gen 2 Fresh"
            }
            return false
        }

        // Release generation 1 and drain deterministically: stale Gen 1 must NOT overwrite Gen 2.
        gen1Release.signal()
        try await drainWithTimeout { await store.drainInFlightTasks() }
        if case .loaded(let finalModel) = store.state(for: reference, accountScope: "account-a") {
            #expect(finalModel.title == "Gen 2 Fresh")
        } else {
            Issue.record("Expected Gen 2 Fresh to remain after Gen 1 settled")
        }
    }

    @Test func storeNeverEvictsVisibleOrJustResolvedEntryUnderConcurrentLoad() async throws {
        let olderHexes = ["1", "2", "3", "4"].map { String(repeating: $0, count: 64) }
        let visibleHex = String(repeating: "5", count: 64)
        let olderRefs: [NostrPublicEventReference] = try olderHexes.map { hex in
            let encoded = try #require(NostrPublicEventReference.encodeNote(eventIdHex: hex))
            return try #require(NostrPublicEventReference.parse("nostr:\(encoded)"))
        }
        let visibleEncoded = try #require(NostrPublicEventReference.encodeNote(eventIdHex: visibleHex))
        let visibleRef = try #require(NostrPublicEventReference.parse("nostr:\(visibleEncoded)"))
        let visibleJSON = try makeEventJSON(id: visibleHex, kind: 1, tags: [], content: "Visible note")
        let olderJSONs = try Dictionary(uniqueKeysWithValues: olderRefs.enumerated().map { index, ref in
            (ref.authoredReference, try makeEventJSON(id: olderHexes[index], kind: 1, tags: [], content: "Older \(index)"))
        })

        let olderRelease = TestLatch()
        let olderEntered = Mutex(0)

        let store = NostrPublicEventStore(
            maxEntries: 4,
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .missing, eventJson: nil, fetchedAt: nil) }
            },
            resolveRemote: { _, ref in
                if ref == visibleRef.authoredReference {
                    return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: visibleJSON, fetchedAt: 200)
                }
                olderEntered.withLock { $0 += 1 }
                try await olderRelease.wait()
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: olderJSONs[ref], fetchedAt: 100)
            }
        )

        store.resolveIfNeeded(
            references: olderRefs,
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await eventually { olderEntered.withLock { $0 } == 4 }

        // Resolve a 5th visible reference while all 4 older entries are still in flight.
        store.resolveIfNeeded(
            references: [visibleRef],
            accountRef: "alice",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        try await eventually {
            if case .loaded(let model) = store.state(for: visibleRef, accountScope: "account-a") {
                return model.summary == "Visible note"
            }
            return false
        }

        // Release older tasks and drain: visibleRef must remain intact (never self-evicted).
        olderRelease.signal()
        try await drainWithTimeout { await store.drainInFlightTasks() }
        if case .loaded(let model) = store.state(for: visibleRef, accountScope: "account-a") {
            #expect(model.summary == "Visible note")
        } else {
            Issue.record("Visible resolved entry must not be evicted")
        }
    }

    @Test func directAccountStoreProfileSelectionClearsNostrCaches() async throws {
        let accountA = AccountSummaryFfi(
            label: "alice",
            accountIdHex: String(repeating: "a", count: 64),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )
        let accountB = AccountSummaryFfi(
            label: "bob",
            accountIdHex: String(repeating: "b", count: 64),
            localSigning: true,
            externalSigning: false,
            signedOut: false,
            running: true,
            unlinked: false
        )

        let cachedNaddr = try makeSampleNaddr()
        let cachedReference = try #require(NostrPublicEventReference.parse(cachedNaddr))
        let inFlightHex = String(repeating: "d", count: 64)
        let inFlightNote = try #require(NostrPublicEventReference.encodeNote(eventIdHex: inFlightHex))
        let inFlightReference = try #require(NostrPublicEventReference.parse(inFlightNote))
        let cachedJSON = try makeEventJSON(kind: 30_023, tags: [["title", "Alice Secret"]], content: "Body")
        let inFlightJSON = try makeEventJSON(id: inFlightHex, kind: 1, tags: [], content: "In-flight note")
        let remoteEntered = TestLatch()
        let remoteRelease = TestLatch()

        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { ref in
                    if ref == cachedReference.authoredReference {
                        return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: cachedJSON, fetchedAt: 100)
                    }
                    return PublicEventPreviewFfi(reference: ref, state: .missing, eventJson: nil, fetchedAt: nil)
                }
            },
            resolveRemote: { _, ref in
                remoteEntered.signal()
                try await remoteRelease.wait()
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: inFlightJSON, fetchedAt: 200)
            }
        )

        let state = AppState.test(nostrPublicEventStore: store)
        state.accountStore.accounts = [accountA, accountB]
        state.activeAccountRef = accountA.label

        let imageURL = try #require(URL(string: "https://cdn.example.com/account-a-img.png"))
        let uiImage = try #require(UIImage(data: Self.validPNGData))
        NostrReaderImageCache.shared.store(uiImage, for: imageURL, accountScope: accountA.accountIdHex)

        // Populate AppState's actual NostrPublicEventStore with both a loaded entry and an in-flight lookup.
        state.nostrPublicEventStore.resolveIfNeeded(
            references: [cachedReference, inFlightReference],
            accountRef: accountA.label,
            accountScope: accountA.accountIdHex,
            runtimeGeneration: state.runtimeGeneration,
            client: nil
        )
        try await eventually {
            if case .loaded = state.nostrPublicEventStore.state(for: cachedReference, accountScope: accountA.accountIdHex) {
                return true
            }
            return false
        }
        try await remoteEntered.wait()

        // Trigger a direct AccountStore.requestProfileSelection() (as happens when A signs out while B stays active).
        #expect(!state.nostrPublicEventStore.states.isEmpty)
        #expect(NostrReaderImageCache.shared.image(for: imageURL, accountScope: accountA.accountIdHex) != nil)
        state.accountStore.requestProfileSelection()
        remoteRelease.signal()
        try await drainWithTimeout { await state.nostrPublicEventStore.drainInFlightTasks() }

        #expect(state.activeAccountRef == nil)
        #expect(NostrReaderImageCache.shared.image(for: imageURL, accountScope: accountA.accountIdHex) == nil)
        #expect(state.nostrPublicEventStore.states.isEmpty)
    }

    @Test func endToEndFullscreenPresentationPreservesImageSessionForSubsequentLoadsAndRetry() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let firstURL = "https://cdn.example.com/fs-first.png"
        let secondURL = "https://cdn.example.com/fs-second.png"
        let json = try makeEventJSON(
            kind: 30_023,
            tags: [["d", Self.sampleSlug], ["title", "Fullscreen Continuity"]],
            content: "Body"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .image(dest: firstURL, title: nil, alt: [.text(content: "First Photo")], classification: .web),
                ]),
                .paragraph(inlines: [
                    .image(dest: secondURL, title: nil, alt: [.text(content: "Second Photo")], classification: .web),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let secondAttempts = Mutex(0)
        let pngData = Self.validPNGData
        let imageSession = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { url in
                if url.absoluteString == secondURL {
                    let count = secondAttempts.withLock { current -> Int in
                        current += 1
                        return current
                    }
                    if count == 1 {
                        throw URLError(.notConnectedToInternet)
                    }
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

        let secondRetryLabel = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Second Photo")
        try await withHostedWindow(host(reader, state: state)) { window in
            try await press(L10n.string("Load images"), in: window)

            // Wait for first image to load and second image to fail with preserved alt text & distinct Retry label.
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "First Photo", in: window) != nil
                    && accessibilityElement(labeled: "Second Photo", in: window) != nil
                    && accessibilityElement(labeled: secondRetryLabel, in: window) != nil
            }

            // Open first image fullscreen, then close fullscreen.
            try await press("First Photo", in: window)
            try await eventually {
                guard let fsView = window.rootViewController?.presentedViewController?.view else { return false }
                fsView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Close"), in: fsView) != nil
            }
            let fsView = try #require(window.rootViewController?.presentedViewController?.view)
            let closeBtn = try #require(accessibilityElement(labeled: L10n.string("Close"), in: fsView))
            #expect(closeBtn.accessibilityActivate() == true)
            try await eventually { window.rootViewController?.presentedViewController == nil }

            // Session must still be active after fullscreen closes: tapping Retry loads Second Photo!
            try await press(secondRetryLabel, in: window)
            try await eventually {
                window.layoutIfNeeded()
                return secondAttempts.withLock { $0 } == 2
                    && accessibilityElement(labeled: secondRetryLabel, in: window) == nil
                    && accessibilityElement(labeled: "Second Photo", in: window) != nil
            }
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func endToEndReaderStaysOpenAcrossSameAccountRuntimeReplacement() async throws {
        try await withTestClient { client in
            let state = AppState.test(client: client)
            state.setPhase(.ready)
            try await client.startRuntime()
            let account = try await client.marmot.createIdentityWithProfile(
                defaultRelays: ["wss://relay.invalid.test"],
                bootstrapRelays: ["wss://relay.invalid.test"]
            ).account
            state.accountStore.accounts = [account]
            state.activeAccountRef = account.label

            let naddr = try makeSampleNaddr()
            let reference = try #require(NostrPublicEventReference.parse(naddr))
            let imageURL = "https://cdn.example.com/bg-keep.png"
            let json = try makeEventJSON(
                kind: 30_023,
                tags: [["d", Self.sampleSlug], ["title", "Resume Safe Article"]],
                content: "Body"
            )
            let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
            let doc = MarkdownDocumentFfi(
                blocks: [
                    .paragraph(inlines: [
                        .image(dest: imageURL, title: nil, alt: [.text(content: "Resume Figure")], classification: .web),
                    ]),
                ],
                truncated: false,
                blankLinesBefore: Data()
            )
            let pngData = Self.validPNGData
            let imageSession = NostrReaderImageSession(
                accountScope: account.accountIdHex,
                cache: NostrReaderImageCache(),
                fetchImage: { _ in pngData }
            )

            struct SheetHost: View {
                let reference: NostrPublicEventReference
                let card: NostrPublicEventCardModel
                let accountScope: String
                let runtimeGeneration: Int
                let doc: MarkdownDocumentFfi
                let imageSession: NostrReaderImageSession
                @State private var isPresented = true

                var body: some View {
                    Text(verbatim: "Chat")
                        .sheet(isPresented: $isPresented) {
                            NostrEventReaderView(
                                reference: reference,
                                card: card,
                                accountScope: accountScope,
                                runtimeGeneration: runtimeGeneration,
                                preparsedDocument: doc,
                                imageSessionOverride: imageSession,
                                authorDisplayNameOverride: { _ in "Alice" }
                            )
                        }
                }
            }

            let initialGeneration = state.runtimeGeneration
            let controller = host(
                SheetHost(
                    reference: reference,
                    card: card,
                    accountScope: account.accountIdHex,
                    runtimeGeneration: initialGeneration,
                    doc: doc,
                    imageSession: imageSession
                ),
                state: state
            )

            try await withHostedWindow(controller) { window in
                try await eventually {
                    guard let sheetView = window.rootViewController?.presentedViewController?.view else { return false }
                    sheetView.layoutIfNeeded()
                    return accessibilityElement(labeled: L10n.string("View image"), in: sheetView) != nil
                }

                let sheetView = try #require(window.rootViewController?.presentedViewController?.view)
                let viewImageBtn = try #require(accessibilityElement(labeled: L10n.string("View image"), in: sheetView))
                #expect(viewImageBtn.accessibilityActivate() == true)
                try await eventually {
                    sheetView.layoutIfNeeded()
                    return accessibilityElement(labeled: "Resume Figure", in: sheetView) != nil
                }

                // Simulate background suspension + foreground resume for the SAME account.
                await state.startRuntimeSuspension().value
                await state.startForegroundActivation().value
                #expect(state.runtimeGeneration > initialGeneration)

                // Reader must remain presented with image consent and loaded image intact.
                try await eventually {
                    guard let currentSheet = window.rootViewController?.presentedViewController?.view else { return false }
                    currentSheet.layoutIfNeeded()
                    return imageSession.hasConsented
                        && accessibilityElement(labeled: "Resume Figure", in: currentSheet) != nil
                }
            }
        }
    }

    @Test func formatsDatesWithSelectedAppLocaleAndRefreshesRelativeMarkdownTimestamps() async throws {
        let sampleDate = Date(timeIntervalSince1970: 1_767_225_600)
        let enCard = NostrEventPreviewCard.formattedCardDate(sampleDate, locale: Locale(identifier: "en_US"))
        let deCard = NostrEventPreviewCard.formattedCardDate(sampleDate, locale: Locale(identifier: "de_DE"))
        let enReader = NostrEventReaderView.formattedReaderDate(sampleDate, locale: Locale(identifier: "en_US"))
        let frReader = NostrEventReaderView.formattedReaderDate(sampleDate, locale: Locale(identifier: "fr_FR"))
        #expect(enCard != deCard)
        #expect(enReader != frReader)

        // Relative Markdown timestamp inside the reader refreshes when the clock invalidates.
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let targetInstant: Int64 = 1_767_225_900
        let nowBox = Mutex(Date(timeIntervalSince1970: TimeInterval(targetInstant - 300)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .text(content: "Starts "),
                    .timestamp(unixSeconds: targetInstant, style: .relative),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let card = NostrPublicEventCardModel.from(
            event: try #require(NostrPublicEvent.decode(from: try makeEventJSON(kind: 30_023, tags: [["title", "Event"]], content: "")))
        )
        let state = AppState.test()
        let expectedBefore = "Starts " + MarkdownTimestampFormatter.text(
            unixSeconds: targetInstant,
            style: .relative,
            now: nowBox.withLock { $0 },
            locale: Locale(identifier: "en_US"),
            timeZone: .autoupdatingCurrent
        )
        let laterDate = Date(timeIntervalSince1970: TimeInterval(targetInstant + 300))
        let expectedAfter = "Starts " + MarkdownTimestampFormatter.text(
            unixSeconds: targetInstant,
            style: .relative,
            now: laterDate,
            locale: Locale(identifier: "en_US"),
            timeZone: .autoupdatingCurrent
        )
        #expect(expectedBefore != expectedAfter)

        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            runtimeGeneration: state.runtimeGeneration,
            preparsedDocument: doc,
            authorDisplayNameOverride: { _ in "Alice" },
            localeOverride: Locale(identifier: "en_US"),
            timestampNowOverride: { nowBox.withLock { $0 } }
        )

        try await withHostedWindow(host(reader, state: state)) { window in
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: expectedBefore, in: window) != nil
            }

            nowBox.withLock { $0 = laterDate }
            state.markdownTimestampClock.invalidate()

            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: expectedAfter, in: window) != nil
            }
        }
    }

    @Test func quotedListsPreserveBothQuoteDepthAndOrderedOrTaskMarkersWhenItemsStartWithImages() throws {
        let orderedImgURL = "https://cdn.example.com/quoted-ordered.png"
        let taskImgURL = "https://cdn.example.com/quoted-task.png"
        let doc = MarkdownDocumentFfi(
            blocks: [
                .blockQuote(
                    blocks: [
                        .listBlock(
                            kind: .ordered(start: 1, delimiter: "."),
                            tight: true,
                            items: [
                                MarkdownListItemFfi(blocks: [
                                    .paragraph(inlines: [
                                        .image(dest: orderedImgURL, title: nil, alt: [.text(content: "First Step")], classification: .web),
                                    ]),
                                ], checked: nil),
                                MarkdownListItemFfi(blocks: [
                                    .paragraph(inlines: [.text(content: "Second step")]),
                                ], checked: nil),
                            ]
                        ),
                        .listBlock(
                            kind: .bullet(marker: "-"),
                            tight: true,
                            items: [
                                MarkdownListItemFfi(blocks: [
                                    .paragraph(inlines: [
                                        .image(dest: taskImgURL, title: nil, alt: [.text(content: "Done Photo")], classification: .web),
                                    ]),
                                ], checked: true),
                            ]
                        ),
                    ],
                    blankLinesBefore: Data()
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let card = NostrPublicEventCardModel.from(
            event: try #require(NostrPublicEvent.decode(from: try makeEventJSON(kind: 30_023, tags: [], content: "")))
        )
        let built = NostrEventReaderDocument.build(for: card, document: doc)

        let orderedImg = try #require(built.imageItems.first { $0.url.absoluteString == orderedImgURL })
        #expect(orderedImg.container == NostrReaderImageContainer(
            quoteDepth: 1,
            listIndentDepth: 0,
            listMarker: .ordered(label: "1.")
        ))

        let taskImg = try #require(built.imageItems.first { $0.url.absoluteString == taskImgURL })
        #expect(taskImg.container == NostrReaderImageContainer(
            quoteDepth: 1,
            listIndentDepth: 0,
            listMarker: .task(done: true)
        ))

        // The second ordered item must keep numbering "2." inside the same quote depth.
        let secondMarkdown = built.items.compactMap { item -> (Int, [MarkdownDisplayListItem.Marker])? in
            guard case .markdown(_, let blocks, let quoteDepth, _) = item else { return nil }
            let markers = blocks.flatMap { block -> [MarkdownDisplayListItem.Marker] in
                if case .list(let listItems, _) = block { return listItems.map(\.marker) }
                return []
            }
            return markers.isEmpty ? nil : (quoteDepth, markers)
        }
        #expect(secondMarkdown.count == 1)
        #expect(secondMarkdown[0].0 == 1)
        #expect(secondMarkdown[0].1 == [.ordered(label: "2.")])
    }

    @Test func tableWithSingleCellImagePreservesRowAndColumnGrouping() throws {
        let cellImgURL = "https://cdn.example.com/cell-chart.png"
        let doc = MarkdownDocumentFfi(
            blocks: [
                .table(
                    alignments: [.none, .none, .none],
                    header: [
                        MarkdownTableCellFfi(inlines: [.text(content: "Name")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Preview")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Notes")]),
                    ],
                    rows: [
                        [
                            MarkdownTableCellFfi(inlines: [.text(content: "Alpha")]),
                            MarkdownTableCellFfi(inlines: [.text(content: "Text")]),
                            MarkdownTableCellFfi(inlines: [.text(content: "Ok")]),
                        ],
                        [
                            MarkdownTableCellFfi(inlines: [.text(content: "Beta")]),
                            MarkdownTableCellFfi(inlines: [
                                .image(dest: cellImgURL, title: nil, alt: [.text(content: "Cell Chart")], classification: .web),
                            ]),
                            MarkdownTableCellFfi(inlines: [.text(content: "Done")]),
                        ],
                        [
                            MarkdownTableCellFfi(inlines: [.text(content: "Gamma")]),
                            MarkdownTableCellFfi(inlines: [.text(content: "More")]),
                            MarkdownTableCellFfi(inlines: [.text(content: "End")]),
                        ],
                    ]
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let card = NostrPublicEventCardModel.from(
            event: try #require(NostrPublicEvent.decode(from: try makeEventJSON(kind: 30_023, tags: [], content: "")))
        )
        let built = NostrEventReaderDocument.build(for: card, document: doc)

        #expect(built.imageItems.map(\.url.absoluteString) == [cellImgURL])

        // Extract paragraph strings in document order alongside image markers.
        var renderedSequence: [String] = []
        for item in built.items {
            switch item {
            case .markdown(_, let blocks, _, _):
                for block in blocks {
                    if case .paragraph(let attr) = block {
                        renderedSequence.append(String(attr.characters))
                    }
                }
            case .image(let img):
                renderedSequence.append("IMG:\(img.altText ?? "")")
            case .plainText(_, let text):
                renderedSequence.append(text)
            }
        }
        // Header and non-image rows stay grouped as single row paragraphs; only the image row splits around its image.
        #expect(renderedSequence == [
            "Name  Preview  Notes",
            "Alpha  Text  Ok",
            "Beta",
            "IMG:Cell Chart",
            "Done",
            "Gamma  More  End",
        ])
    }

    @Test func imagesBeyondReaderCapPreserveReadableAltTextAndLinkDestination() throws {
        let linked33Dest = "https://report.example.com/overflow-33"
        let linked33Img = "https://cdn.example.com/img-33.png"
        let unlinked34Img = "https://cdn.example.com/img-34.png"

        var blocks: [MarkdownBlockFfi] = (1...32).map { index in
            .paragraph(inlines: [
                .image(
                    dest: "https://cdn.example.com/img-\(index).png",
                    title: nil,
                    alt: [.text(content: "Image \(index)")],
                    classification: .web
                ),
            ])
        }
        // 33rd image wrapped in an outer link + 34th standalone image.
        blocks.append(.paragraph(inlines: [
            .link(
                dest: linked33Dest,
                title: nil,
                children: [
                    .image(
                        dest: linked33Img,
                        title: nil,
                        alt: [.text(content: "Thirty-Third Linked Chart")],
                        classification: .web
                    ),
                ],
                classification: .web,
                verdict: .external(
                    url: linked33Dest,
                    displayHost: MarkdownLinkDisplayHostFfi(ascii: "report.example.com", unicode: "report.example.com"),
                    confirmationReasons: []
                )
            ),
        ]))
        blocks.append(.paragraph(inlines: [
            .image(
                dest: unlinked34Img,
                title: nil,
                alt: [.text(content: "Thirty-Fourth Diagram")],
                classification: .web
            ),
        ]))

        let doc = MarkdownDocumentFfi(blocks: blocks, truncated: false, blankLinesBefore: Data())
        let card = NostrPublicEventCardModel.from(
            event: try #require(NostrPublicEvent.decode(from: try makeEventJSON(kind: 30_023, tags: [], content: "")))
        )
        let built = NostrEventReaderDocument.build(for: card, document: doc)

        // Cap stays strictly at 32 promoted reader images.
        #expect(built.imageItems.count == NostrEventReaderDocument.maxReaderImages)

        // Overflow images remain rendered in prose with readable alt text and preserved links.
        var foundLinked33 = false
        var foundUnlinked34 = false
        for item in built.items {
            guard case .markdown(_, let displayBlocks, _, _) = item else { continue }
            for block in displayBlocks {
                guard case .paragraph(let text) = block else { continue }
                let plain = String(text.characters)
                if plain.contains("Thirty-Third Linked Chart") {
                    let hasExpectedLink = text.runs.contains { $0.link?.absoluteString == linked33Dest }
                    #expect(hasExpectedLink)
                    foundLinked33 = true
                }
                if plain.contains("Thirty-Fourth Diagram") {
                    let hasImageDestLink = text.runs.contains { $0.link?.absoluteString == unlinked34Img }
                    #expect(hasImageDestLink)
                    foundUnlinked34 = true
                }
            }
        }
        #expect(foundLinked33)
        #expect(foundUnlinked34)
    }

    @Test func endToEndFailedImagesPreserveAltTextAndDistinctRetryLabels() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let firstURL = "https://cdn.example.com/fail-arch.png"
        let secondURL = "https://cdn.example.com/fail-latency.png"
        let json = try makeEventJSON(kind: 30_023, tags: [["title", "Failed Alt Test"]], content: "Body")
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .image(dest: firstURL, title: nil, alt: [.text(content: "Architecture Diagram")], classification: .web),
                ]),
                .paragraph(inlines: [
                    .image(dest: secondURL, title: nil, alt: [.text(content: "Latency Chart")], classification: .web),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let secondRetryCount = Mutex(0)
        let pngData = Self.validPNGData
        let session = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { url in
                if url.absoluteString == secondURL {
                    let attempt = secondRetryCount.withLock { c -> Int in
                        c += 1
                        return c
                    }
                    if attempt >= 2 {
                        return pngData
                    }
                }
                throw URLError(.notConnectedToInternet)
            }
        )

        let state = AppState.test()
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            runtimeGeneration: state.runtimeGeneration,
            preparsedDocument: doc,
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        let archRetry = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Architecture Diagram")
        let latencyRetry = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Latency Chart")
        #expect(archRetry != latencyRetry)

        try await withHostedWindow(host(reader, state: state)) { window in
            try await press(L10n.string("Load images"), in: window)

            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Architecture Diagram", in: window) != nil
                    && accessibilityElement(labeled: "Latency Chart", in: window) != nil
                    && accessibilityElement(labeled: archRetry, in: window) != nil
                    && accessibilityElement(labeled: latencyRetry, in: window) != nil
            }

            // Retrying only the second image recovers it while leaving the first failed image's Retry distinct.
            try await press(latencyRetry, in: window)
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: latencyRetry, in: window) == nil
                    && accessibilityElement(labeled: archRetry, in: window) != nil
                    && accessibilityElement(labeled: "Latency Chart", in: window) != nil
            }
        }
    }

    @Test func endToEndLinkedImageRetainsFullscreenViewingAndSafeLinkAction() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imgURL = "https://cdn.example.com/linked-chart.png"
        let destURL = try #require(URL(string: "https://report.example.com/2026"))
        let json = try makeEventJSON(kind: 30_023, tags: [["title", "Linked Image Post"]], content: "Body")
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .link(
                        dest: destURL.absoluteString,
                        title: nil,
                        children: [
                            .image(dest: imgURL, title: nil, alt: [.text(content: "Linked Chart")], classification: .web),
                        ],
                        classification: .web,
                        verdict: .external(
                            url: destURL.absoluteString,
                            displayHost: MarkdownLinkDisplayHostFfi(ascii: "report.example.com", unicode: "report.example.com"),
                            confirmationReasons: [.labelNotUrl]
                        )
                    ),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let openedURLs = Mutex<[URL]>([])
        let pngData = Self.validPNGData
        let session = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { _ in pngData }
        )

        let state = AppState.test()
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            runtimeGeneration: state.runtimeGeneration,
            preparsedDocument: doc,
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" },
            onOpenExternalURLOverride: { url in openedURLs.withLock { $0.append(url) } }
        )

        let linkActionLabel = NostrReaderImageSlotView.openLinkAccessibilityLabel(for: destURL)
        try await withHostedWindow(host(reader, state: state)) { window in
            // Safe link action is accessible and routes through confirmation sheet (verdict preserved).
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: linkActionLabel, in: window) != nil
            }
            try await press(linkActionLabel, in: window)
            try await eventually {
                guard let sheetView = window.rootViewController?.presentedViewController?.view else { return false }
                sheetView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Open Link"), in: sheetView) != nil
            }
            let sheetView = try #require(window.rootViewController?.presentedViewController?.view)
            let confirmBtn = try #require(accessibilityElement(labeled: L10n.string("Open Link"), in: sheetView))
            #expect(confirmBtn.accessibilityActivate() == true)
            try await eventually {
                openedURLs.withLock { $0 } == [destURL]
                    && window.rootViewController?.presentedViewController == nil
            }

            // Loading and tapping the image itself still opens fullscreen viewing.
            try await press(L10n.string("View image"), in: window)
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Linked Chart", in: window) != nil
                    && accessibilityElement(labeled: L10n.string("View image"), in: window) == nil
            }
            try await press("Linked Chart", in: window)
            try await eventually {
                guard let fsView = window.rootViewController?.presentedViewController?.view else { return false }
                fsView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Close"), in: fsView) != nil
            }
        }
    }

    @Test func endToEndDismissingReaderWhileAuthorProfileIsPushedInvalidatesImageSession() async throws {
        let naddr = try makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imgURL = try #require(URL(string: "https://cdn.example.com/swipe-dismiss.png"))
        let json = try makeEventJSON(kind: 30_023, tags: [["title", "Swipe Dismiss"]], content: "Body")
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .image(dest: imgURL.absoluteString, title: nil, alt: [.text(content: "In-Flight Photo")], classification: .web),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let cache = NostrReaderImageCache()
        let fetchEntered = TestLatch()
        let fetchRelease = TestLatch()
        let pngData = Self.validPNGData
        let session = NostrReaderImageSession(
            accountScope: "account-a",
            cache: cache,
            fetchImage: { _ in
                fetchEntered.signal()
                try await fetchRelease.wait()
                return pngData
            }
        )

        let hostState = SwipeDismissSheetHost()
        let state = AppState.test()

        struct HostView: View {
            @Bindable var hostState: SwipeDismissSheetHost
            let reference: NostrPublicEventReference
            let card: NostrPublicEventCardModel
            let doc: MarkdownDocumentFfi
            let session: NostrReaderImageSession
            let runtimeGeneration: Int

            var body: some View {
                Color.clear
                    .sheet(isPresented: $hostState.isPresented) {
                        NostrEventReaderView(
                            reference: reference,
                            card: card,
                            accountScope: "account-a",
                            runtimeGeneration: runtimeGeneration,
                            preparsedDocument: doc,
                            imageSessionOverride: session,
                            authorDisplayNameOverride: { _ in "Alice Author" }
                        )
                    }
            }
        }

        let view = HostView(
            hostState: hostState,
            reference: reference,
            card: card,
            doc: doc,
            session: session,
            runtimeGeneration: state.runtimeGeneration
        )
        try await withHostedWindow(host(view, state: state)) { window in
            try await eventually {
                guard let sheetView = window.rootViewController?.presentedViewController?.view else { return false }
                sheetView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("View image"), in: sheetView) != nil
            }
            let sheetView = try #require(window.rootViewController?.presentedViewController?.view)
            let loadButton = try #require(accessibilityElement(labeled: L10n.string("View image"), in: sheetView))
            #expect(loadButton.accessibilityActivate() == true)
            try await fetchEntered.wait()

            // Push the author profile inside the reader's NavigationStack.
            let authorButton = try #require(accessibilityElement(labeled: "Alice Author", in: sheetView))
            #expect(authorButton.accessibilityActivate() == true)
            try await eventually {
                sheetView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Close"), in: sheetView) == nil
            }

            // Dismiss the reader sheet (like a swipe-down) while the author profile is still pushed.
            hostState.isPresented = false
            try await eventually { window.rootViewController?.presentedViewController == nil }

            // Release the in-flight download and drain with bounded timeout: late completion must be rejected and not cached.
            fetchRelease.signal()
            try await drainWithTimeout { await session.drainInFlightTasks() }
            #expect(cache.image(for: imgURL, accountScope: "account-a") == nil)
        }
    }

    private func drainWithTimeout(
        timeout: Duration = TestLatch.defaultTimeout,
        sourceLocation: SourceLocation = #_sourceLocation,
        _ operation: @escaping @MainActor () async -> Void
    ) async throws {
        let done = TestLatch()
        let task = Task { @MainActor in
            await operation()
            done.signal()
        }
        defer { task.cancel() }
        try await done.wait(timeout: timeout, sourceLocation: sourceLocation)
    }
}

@MainActor
@Observable
private final class SwipeDismissSheetHost {
    var isPresented = true
}
