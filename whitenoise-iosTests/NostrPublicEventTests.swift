import Foundation
import MarmotKit
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

@Suite(.serialized)
@MainActor
struct NostrPublicEventTests {
    // MARK: - Reference Parsing & Extraction

    @Test func parsesValidNoteNeventAndNaddrReferencesAndDeduplicates() throws {
        let note = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let nevent = try #require(
            NostrPublicEventReference.encodeNevent(
                eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex,
                authorPubkeyHex: NostrPublicEventTestFixtures.sampleAuthorHex,
                kind: 1,
                relays: ["wss://relay.example.com"]
            )
        )
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()

        let parsedNote = try #require(NostrPublicEventReference.parse("nostr:\(note)"))
        let parsedNevent = try #require(NostrPublicEventReference.parse(nevent))
        let parsedNaddr = try #require(NostrPublicEventReference.parse(naddr))

        #expect(parsedNote.isValid)
        #expect(parsedNote.kind == .note)
        #expect(parsedNote.eventIdHex == NostrPublicEventTestFixtures.sampleEventIDHex)
        #expect(parsedNote.authoredReference == "nostr:\(note)")

        #expect(parsedNevent.isValid)
        #expect(parsedNevent.kind == .nevent)
        #expect(parsedNevent.eventIdHex == NostrPublicEventTestFixtures.sampleEventIDHex)
        #expect(parsedNevent.authorPubkeyHex == NostrPublicEventTestFixtures.sampleAuthorHex)
        #expect(parsedNevent.addressKind == 1)
        #expect(parsedNote.stableId == parsedNevent.stableId)

        #expect(parsedNaddr.isValid)
        #expect(parsedNaddr.kind == .naddr)
        #expect(parsedNaddr.identifier == NostrPublicEventTestFixtures.sampleSlug)
        #expect(parsedNaddr.authorPubkeyHex == NostrPublicEventTestFixtures.sampleAuthorHex)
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
        let npub = try #require(
            IdentityPresentation.canonicalNpub(accountIdHex: NostrPublicEventTestFixtures.sampleAuthorHex)
        )
        let note = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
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
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            createdAt: 1_767_225_600,
            kind: 30_023,
            tags: [
                ["d", NostrPublicEventTestFixtures.sampleSlug],
                ["title", "White Noise in 2026, in your words"],
                ["summary", "Community reflections and eight charts."],
                ["published_at", "1767200000"],
                ["image", "https://cdn.example.com/cover.png"],
            ],
            content: "Hello ![chart](https://cdn.example.com/1.png) world."
        )
        let preview = PublicEventPreviewFfi(
            reference: try NostrPublicEventTestFixtures.makeSampleNaddr(),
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
        let skewedJSON = try NostrPublicEventTestFixtures.makeEventJSON(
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
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [
                ["d", NostrPublicEventTestFixtures.sampleSlug],
                ["title", "White Noise in 2026, in your words"],
                ["image", coverURL],
            ],
            content: "Fallback body"
        )
        let event = try #require(NostrPublicEvent.decode(from: json))
        let card = NostrPublicEventCardModel.from(event: event)
        let markdown = NostrPublicEventTestFixtures.makeArticleDocumentWithEightInlineImages(
            coverURL: coverURL,
            bodyImageURLs: bodyImageURLs
        )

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
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(kind: 30_023, tags: [], content: "")
                )
            )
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let jsonA = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["title", "Account A Post"]],
            content: "Body A"
        )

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
        try await NostrPublicEventTestFixtures.drainWithTimeout { await store.drainInFlightTasks() }

        #expect(store.state(for: reference, accountScope: "account-a") == .loading)
        #expect(store.state(for: reference, accountScope: "account-b") == .loading)
    }

    @Test(.marmotRuntimeConcurrencyLimit, .sharedAvatarCacheAccess)
    func wipingInactiveProfilePreservesActiveProfileLoadedAndInFlightCards() async throws {
        let activeLoadedHex = String(repeating: "a", count: 64)
        let activeInFlightHex = String(repeating: "b", count: 64)
        let inactiveHex = String(repeating: "c", count: 64)
        let activeLoadedBech32 = try #require(NostrPublicEventReference.encodeNote(eventIdHex: activeLoadedHex))
        let activeInFlightBech32 = try #require(NostrPublicEventReference.encodeNote(eventIdHex: activeInFlightHex))
        let inactiveBech32 = try #require(NostrPublicEventReference.encodeNote(eventIdHex: inactiveHex))
        let activeLoadedRef = try #require(NostrPublicEventReference.parse("nostr:\(activeLoadedBech32)"))
        let activeInFlightRef = try #require(NostrPublicEventReference.parse("nostr:\(activeInFlightBech32)"))
        let inactiveRef = try #require(NostrPublicEventReference.parse("nostr:\(inactiveBech32)"))

        let activeLoadedJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            id: activeLoadedHex, kind: 1, tags: [], content: "Active already loaded"
        )
        let activeInFlightJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            id: activeInFlightHex, kind: 1, tags: [], content: "Active in flight"
        )
        let inactiveJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            id: inactiveHex, kind: 1, tags: [], content: "Inactive profile note"
        )

        let activeRemoteEntered = TestLatch()
        let activeRemoteRelease = TestLatch()
        let inactiveRemoteEntered = TestLatch()
        let inactiveRemoteRelease = TestLatch()
        defer {
            activeRemoteRelease.signal()
            inactiveRemoteRelease.signal()
        }

        try await withTestClient { client in
            try await client.startRuntime()
            let accountA = try await client.marmot.createIdentityWithProfile(
                defaultRelays: MarmotClient.unreachableTestRelays,
                bootstrapRelays: MarmotClient.unreachableTestRelays
            ).account
            let accountBSnapshot = try await client.marmot.beginOnboarding(
                nsec: TestKeys.randomNsec(),
                options: AccountSetupOptions.importOptions(runtimeRelays: MarmotClient.unreachableTestRelays)
            )
            let accountB = try #require(
                try await client.listAccounts().first { $0.accountIdHex == accountBSnapshot.accountIdHex }
            )
            #expect(accountA.accountIdHex != accountB.accountIdHex)
            #expect(accountA.label != accountB.label)

            let activeLabel = accountA.label
            let store = NostrPublicEventStore(
                readCached: { accountRef, refs in
                    refs.map { ref in
                        if accountRef == activeLabel, ref == activeLoadedRef.authoredReference {
                            return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: activeLoadedJSON, fetchedAt: 100)
                        }
                        return PublicEventPreviewFfi(reference: ref, state: .missing, eventJson: nil, fetchedAt: nil)
                    }
                },
                resolveRemote: { accountRef, ref in
                    if accountRef == activeLabel {
                        activeRemoteEntered.signal()
                        try await activeRemoteRelease.wait()
                        return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: activeInFlightJSON, fetchedAt: 200)
                    }
                    inactiveRemoteEntered.signal()
                    try await inactiveRemoteRelease.wait()
                    return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: inactiveJSON, fetchedAt: 200)
                }
            )

            let inactiveIdHex = accountB.accountIdHex
            let reads = AccountRefreshReads(
                listAccounts: { client in
                    try await client.listAccounts().map { summary in
                        guard summary.accountIdHex == inactiveIdHex else { return summary }
                        return AccountSummaryFfi(
                            label: summary.label,
                            accountIdHex: summary.accountIdHex,
                            localSigning: summary.localSigning,
                            externalSigning: summary.externalSigning,
                            signedOut: true,
                            running: false,
                            unlinked: true
                        )
                    }
                },
                onboardingSnapshot: { _, _ in nil }
            )

            let state = AppState.test(
                client: client,
                nostrPublicEventStore: store,
                accountRefreshReads: reads
            )
            state.setAppSceneActive(true)
            state.setPhase(.ready)
            try await state.refreshAccounts(refreshUnreadSummaries: false)
            state.activeAccountRef = accountA.label

            let activeImageURL = try #require(URL(string: "https://cdn.example.com/active.png"))
            let inactiveImageURL = try #require(URL(string: "https://cdn.example.com/inactive.png"))
            let image = try #require(UIImage(data: NostrPublicEventTestFixtures.validPNGData))
            state.nostrReaderImageCache.store(image, for: activeImageURL, accountScope: accountA.accountIdHex)
            state.nostrReaderImageCache.store(image, for: inactiveImageURL, accountScope: accountB.accountIdHex)

            // Start active profile A (1 cached + 1 in-flight) and inactive profile B (1 in-flight).
            state.nostrPublicEventStore.resolveIfNeeded(
                references: [activeLoadedRef, activeInFlightRef],
                accountRef: accountA.label,
                accountScope: accountA.accountIdHex,
                runtimeGeneration: state.runtimeGeneration,
                client: client
            )
            state.nostrPublicEventStore.resolveIfNeeded(
                references: [inactiveRef],
                accountRef: accountB.label,
                accountScope: accountB.accountIdHex,
                runtimeGeneration: state.runtimeGeneration,
                client: client
            )
            try await eventually {
                if case .loaded(let model) = state.nostrPublicEventStore.state(for: activeLoadedRef, accountScope: accountA.accountIdHex) {
                    return model.summary == "Active already loaded"
                }
                return false
            }
            try await activeRemoteEntered.wait()
            try await inactiveRemoteEntered.wait()

            // Exercise the real inactive-profile wipe path (`removeUnlinkedAccount` -> `wipeAccount(..., routesAway: false)`).
            try await state.removeUnlinkedAccount(accountRef: accountB.accountIdHex)

            // Inactive profile B was actually wiped; active profile A stays active with loaded card and cached image intact.
            #expect(!state.accounts.contains { $0.accountIdHex == accountB.accountIdHex })
            #expect(state.activeAccountRef == accountA.label)
            if case .loaded(let model) = state.nostrPublicEventStore.state(for: activeLoadedRef, accountScope: accountA.accountIdHex) {
                #expect(model.summary == "Active already loaded")
            } else {
                Issue.record("Wiping inactive profile must not clear active profile's loaded card")
            }
            #expect(state.nostrReaderImageCache.image(for: activeImageURL, accountScope: accountA.accountIdHex) != nil)
            #expect(state.nostrReaderImageCache.image(for: inactiveImageURL, accountScope: accountB.accountIdHex) == nil)

            // Release both in-flight tasks: A's in-flight lookup completes cleanly, while B's late completion is dropped.
            activeRemoteRelease.signal()
            inactiveRemoteRelease.signal()
            try await NostrPublicEventTestFixtures.drainWithTimeout {
                await state.nostrPublicEventStore.drainInFlightTasks()
            }

            if case .loaded(let settledA) = state.nostrPublicEventStore.state(for: activeInFlightRef, accountScope: accountA.accountIdHex) {
                #expect(settledA.summary == "Active in flight")
            } else {
                Issue.record("Wiping inactive profile must not cancel or drop active profile's in-flight lookup")
            }
            #expect(state.nostrPublicEventStore.state(for: inactiveRef, accountScope: accountB.accountIdHex) == .loading)
        }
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

        let pngData = NostrPublicEventTestFixtures.validPNGData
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
        try await NostrPublicEventTestFixtures.drainWithTimeout { await session.drainInFlightTasks() }

        if case .loaded = session.state(for: item2) {
            Issue.record("Invalidated reader session must drop late image completion")
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func realMarmotMarkdownRoundTripExtractsReferencesAndInterleavesArticleImages() async throws {
        try await withTestClient { client in
            let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
            let chatDoc = await client.parseMarkdown(text: "Read this article: \(naddr)")
            let extracted = NostrPublicEventReference.extract(from: chatDoc, plaintext: "Read this article: \(naddr)")
            #expect(extracted.count == 1)
            #expect(extracted[0].isValid)
            #expect(extracted[0].authoredReference == naddr)
            #expect(extracted[0].identifier == NostrPublicEventTestFixtures.sampleSlug)

            let articleMarkdown = """
            Intro paragraph with [project site](https://example.com/project).

            ![Chart One](https://cdn.example.com/chart-1.png)

            Middle paragraph.

            ![Chart Two](https://cdn.example.com/chart-2.png)

            Closing paragraph.
            """
            let parsedArticle = await client.parseMarkdown(text: articleMarkdown)
            let json = try NostrPublicEventTestFixtures.makeEventJSON(
                kind: 30_023,
                tags: [
                    ["d", NostrPublicEventTestFixtures.sampleSlug],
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
        let trailingNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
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
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(kind: 30_023, tags: [], content: "")
                )
            )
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
            case .tableRow, .plainText:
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

    @Test func listItemWithQuotedImagePreservesBothListMarkerAndQuoteDepth() throws {
        let imgURL = "https://cdn.example.com/list-quote-photo.png"
        let doc = MarkdownDocumentFfi(
            blocks: [
                .listBlock(
                    kind: .bullet(marker: "-"),
                    tight: true,
                    items: [
                        MarkdownListItemFfi(
                            blocks: [
                                .blockQuote(
                                    blocks: [
                                        .paragraph(inlines: [
                                            .image(
                                                dest: imgURL,
                                                title: nil,
                                                alt: [.text(content: "Quoted List Photo")],
                                                classification: .web
                                            ),
                                        ]),
                                    ],
                                    blankLinesBefore: Data()
                                ),
                            ],
                            checked: nil
                        ),
                    ]
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let card = NostrPublicEventCardModel.from(
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(kind: 30_023, tags: [], content: "")
                )
            )
        )
        let built = NostrEventReaderDocument.build(for: card, document: doc)
        let image = try #require(built.imageItems.first { $0.url.absoluteString == imgURL })
        #expect(image.container == NostrReaderImageContainer(
            quoteDepth: 1,
            listIndentDepth: 0,
            listMarker: .bullet
        ))
    }

    @Test func storeRevalidatesCachedArticlesThroughMdkAndPreservesContentOnFailedRefresh() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let revision1 = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Revision 1"]], content: "V1"
        )
        let revision2 = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Revision 2"]], content: "V2"
        )
        let revision3 = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Revision 3"]], content: "V3"
        )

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
        try await NostrPublicEventTestFixtures.drainWithTimeout { await store.drainInFlightTasks() }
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let gen1JSON = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Gen 1 Stale"]], content: "Old"
        )
        let gen2JSON = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Gen 2 Fresh"]], content: "New"
        )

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
        try await NostrPublicEventTestFixtures.drainWithTimeout { await store.drainInFlightTasks() }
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
        let visibleJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            id: visibleHex, kind: 1, tags: [], content: "Visible note"
        )
        let olderJSONs = try Dictionary(uniqueKeysWithValues: olderRefs.enumerated().map { index, ref in
            (
                ref.authoredReference,
                try NostrPublicEventTestFixtures.makeEventJSON(
                    id: olderHexes[index], kind: 1, tags: [], content: "Older \(index)"
                )
            )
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
        try await NostrPublicEventTestFixtures.drainWithTimeout { await store.drainInFlightTasks() }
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

        let cachedNaddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let cachedReference = try #require(NostrPublicEventReference.parse(cachedNaddr))
        let inFlightHex = String(repeating: "d", count: 64)
        let inFlightNote = try #require(NostrPublicEventReference.encodeNote(eventIdHex: inFlightHex))
        let inFlightReference = try #require(NostrPublicEventReference.parse(inFlightNote))
        let cachedJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Alice Secret"]], content: "Body"
        )
        let inFlightJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            id: inFlightHex, kind: 1, tags: [], content: "In-flight note"
        )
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
        let uiImage = try #require(UIImage(data: NostrPublicEventTestFixtures.validPNGData))
        state.nostrReaderImageCache.store(uiImage, for: imageURL, accountScope: accountA.accountIdHex)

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

        // Trigger a direct AccountStore.requestProfileSelection().
        #expect(!state.nostrPublicEventStore.states.isEmpty)
        #expect(state.nostrReaderImageCache.image(for: imageURL, accountScope: accountA.accountIdHex) != nil)
        state.accountStore.requestProfileSelection()
        remoteRelease.signal()
        try await NostrPublicEventTestFixtures.drainWithTimeout {
            await state.nostrPublicEventStore.drainInFlightTasks()
        }

        #expect(state.activeAccountRef == nil)
        #expect(state.nostrReaderImageCache.image(for: imageURL, accountScope: accountA.accountIdHex) == nil)
        #expect(state.nostrPublicEventStore.states.isEmpty)
    }

    @Test func formatsDatesWithSelectedAppLocale() {
        let sampleDate = Date(timeIntervalSince1970: 1_767_225_600)
        let enCard = NostrEventPreviewCard.formattedCardDate(sampleDate, locale: Locale(identifier: "en_US"))
        let deCard = NostrEventPreviewCard.formattedCardDate(sampleDate, locale: Locale(identifier: "de_DE"))
        let enReader = NostrEventReaderView.formattedReaderDate(sampleDate, locale: Locale(identifier: "en_US"))
        let frReader = NostrEventReaderView.formattedReaderDate(sampleDate, locale: Locale(identifier: "fr_FR"))
        #expect(enCard != deCard)
        #expect(enReader != frReader)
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
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(kind: 30_023, tags: [], content: "")
                )
            )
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

    @Test func tableWithSingleCellImagePreservesSharedRowContainerAndColumnGrouping() throws {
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
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(kind: 30_023, tags: [], content: "")
                )
            )
        )
        let built = NostrEventReaderDocument.build(for: card, document: doc)

        #expect(built.imageItems.map(\.url.absoluteString) == [cellImgURL])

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
            case .tableRow(let row):
                let cellDescriptions = row.cells.map { cell -> String in
                    cell.segments.map { segment -> String in
                        switch segment {
                        case .markdown(_, let blocks):
                            return blocks.compactMap { block -> String? in
                                if case .paragraph(let attr) = block { return String(attr.characters) }
                                return nil
                            }.joined(separator: " ")
                        case .image(let img):
                            return "IMG:\(img.altText ?? "")"
                        }
                    }.joined(separator: "+")
                }
                renderedSequence.append("ROW[\(cellDescriptions.joined(separator: "|"))]")
            case .plainText(_, let text):
                renderedSequence.append(text)
            }
        }
        // Header and non-image rows stay grouped as single row paragraphs; the image row stays grouped in one .tableRow item.
        #expect(renderedSequence == [
            "Name  Preview  Notes",
            "Alpha  Text  Ok",
            "ROW[Beta|IMG:Cell Chart|Done]",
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
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(kind: 30_023, tags: [], content: "")
                )
            )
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

    @Test func coverImageCountsTowardThirtyTwoImageCap() throws {
        let coverURL = "https://cdn.example.com/distinct-cover.png"
        let overflowDest = "https://report.example.com/overflow-32"
        var blocks: [MarkdownBlockFfi] = (1...31).map { index in
            .paragraph(inlines: [
                .image(
                    dest: "https://cdn.example.com/body-\(index).png",
                    title: nil,
                    alt: [.text(content: "Body \(index)")],
                    classification: .web
                ),
            ])
        }
        blocks.append(.paragraph(inlines: [
            .link(
                dest: overflowDest,
                title: nil,
                children: [
                    .image(
                        dest: "https://cdn.example.com/body-32.png",
                        title: nil,
                        alt: [.text(content: "Overflow 32nd Body Image")],
                        classification: .web
                    ),
                ],
                classification: .web,
                verdict: .external(
                    url: overflowDest,
                    displayHost: MarkdownLinkDisplayHostFfi(ascii: "report.example.com", unicode: "report.example.com"),
                    confirmationReasons: []
                )
            ),
        ]))

        let card = NostrPublicEventCardModel.from(
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(
                        kind: 30_023,
                        tags: [["title", "Cover Cap"], ["image", coverURL]],
                        content: "Body"
                    )
                )
            )
        )
        let built = NostrEventReaderDocument.build(
            for: card,
            document: MarkdownDocumentFfi(blocks: blocks, truncated: false, blankLinesBefore: Data())
        )

        #expect(built.imageItems.count == NostrEventReaderDocument.maxReaderImages)
        #expect(built.imageItems.first?.isCover == true)
        #expect(built.imageItems.first?.url.absoluteString == coverURL)
        #expect(!built.imageItems.contains { $0.url.absoluteString == "https://cdn.example.com/body-32.png" })

        let overflowPreserved = built.items.contains { item in
            guard case .markdown(_, let displayBlocks, _, _) = item else { return false }
            return displayBlocks.contains { block in
                guard case .paragraph(let text) = block else { return false }
                return String(text.characters).contains("Overflow 32nd Body Image")
                    && text.runs.contains { $0.link?.absoluteString == overflowDest }
            }
        }
        #expect(overflowPreserved)
    }

    @Test func readerLoadingStateDistinguishesPendingParseFromCompletedFallback() {
        #expect(
            NostrEventReaderView.shouldShowLoadingState(
                hasBody: true,
                hasDocument: false,
                isParsingMarkdown: false,
                hasCompletedParseAttempt: false
            )
        )
        #expect(
            NostrEventReaderView.shouldShowLoadingState(
                hasBody: true,
                hasDocument: false,
                isParsingMarkdown: true,
                hasCompletedParseAttempt: false
            )
        )
        #expect(
            !NostrEventReaderView.shouldShowLoadingState(
                hasBody: true,
                hasDocument: true,
                isParsingMarkdown: false,
                hasCompletedParseAttempt: true
            )
        )
        #expect(
            !NostrEventReaderView.shouldShowLoadingState(
                hasBody: true,
                hasDocument: false,
                isParsingMarkdown: false,
                hasCompletedParseAttempt: true
            )
        )
        #expect(
            !NostrEventReaderView.shouldShowLoadingState(
                hasBody: false,
                hasDocument: false,
                isParsingMarkdown: false,
                hasCompletedParseAttempt: false
            )
        )
    }

    @Test func accessibilityLabelsUseCompleteLocalizedFormatStrings() throws {
        let destURL = try #require(URL(string: "https://report.example.com/2026"))

        withAppLanguage(.english) {
            #expect(NostrReaderImageSlotView.retryAccessibilityLabel(for: "Latency Chart") == "Retry, Latency Chart")
            #expect(NostrReaderImageSlotView.retryAccessibilityLabel(for: nil) == "Retry")
            #expect(
                NostrReaderImageSlotView.openLinkAccessibilityLabel(for: destURL)
                    == "Open link, report.example.com/2026"
            )
        }

        withAppLanguage(.german) {
            let retryLabel = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Latency Chart")
            let linkLabel = NostrReaderImageSlotView.openLinkAccessibilityLabel(for: destURL)
            #expect(retryLabel.contains("Latency Chart"))
            #expect(retryLabel != "Retry, Latency Chart")
            #expect(linkLabel.contains("report.example.com/2026"))
            #expect(linkLabel != "Open link, report.example.com/2026")
        }
    }

    @Test func inlineCoverImageUsesReservedSlotAfter31BodyImages() throws {
        let coverURL = "https://cdn.example.com/inline-cover.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", "cover-at-32"], ["title", "Cover At 32"], ["image", coverURL]],
            content: "Body with 31 images before inline cover"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))

        var blocks: [MarkdownBlockFfi] = (1...31).map { idx in
            .paragraph(inlines: [
                .image(
                    dest: "https://cdn.example.com/body-\(idx).png",
                    title: nil,
                    alt: [.text(content: "Body \(idx)")],
                    classification: .web
                ),
            ])
        }
        blocks.append(
            .paragraph(inlines: [
                .text(content: "Before inline cover"),
                .softBreak,
                .image(
                    dest: coverURL,
                    title: nil,
                    alt: [.text(content: "Inline Cover")],
                    classification: .web
                ),
            ])
        )
        blocks.append(
            .paragraph(inlines: [
                .image(
                    dest: "https://cdn.example.com/overflow-33.png",
                    title: nil,
                    alt: [.text(content: "Overflow 33")],
                    classification: .web
                ),
            ])
        )

        let built = NostrEventReaderDocument.build(
            for: card,
            document: MarkdownDocumentFfi(blocks: blocks, truncated: false, blankLinesBefore: Data())
        )

        #expect(built.imageItems.count == NostrEventReaderDocument.maxReaderImages)
        // Cover stays at its authored 32nd inline position instead of being prepended to index 0.
        #expect(built.imageItems.first?.url.absoluteString == "https://cdn.example.com/body-1.png")
        #expect(built.imageItems.last?.url.absoluteString == coverURL)
        #expect(built.imageItems.last?.altText == "Inline Cover")
        #expect(!built.imageItems.contains { $0.url.absoluteString == "https://cdn.example.com/overflow-33.png" })
    }

    @Test func inlineCoverImageInTableUsesReservedSlotAfter31BodyImages() throws {
        let coverURL = "https://cdn.example.com/table-inline-cover.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", "table-cover-at-32"], ["title", "Table Cover At 32"], ["image", coverURL]],
            content: "Body with 31 images before inline cover inside a table"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))

        var blocks: [MarkdownBlockFfi] = (1...31).map { idx in
            .paragraph(inlines: [
                .image(
                    dest: "https://cdn.example.com/body-\(idx).png",
                    title: nil,
                    alt: [.text(content: "Body \(idx)")],
                    classification: .web
                ),
            ])
        }
        blocks.append(
            .table(
                alignments: [.none, .none],
                header: [
                    MarkdownTableCellFfi(inlines: [.text(content: "Label")]),
                    MarkdownTableCellFfi(inlines: [.text(content: "Artwork")]),
                ],
                rows: [
                    [
                        MarkdownTableCellFfi(inlines: [.text(content: "Cover Row")]),
                        MarkdownTableCellFfi(inlines: [
                            .image(
                                dest: coverURL,
                                title: nil,
                                alt: [.text(content: "Table Cover")],
                                classification: .web
                            ),
                        ]),
                    ],
                ]
            )
        )
        blocks.append(
            .paragraph(inlines: [
                .image(
                    dest: "https://cdn.example.com/overflow-table-33.png",
                    title: nil,
                    alt: [.text(content: "Overflow 33")],
                    classification: .web
                ),
            ])
        )

        let built = NostrEventReaderDocument.build(
            for: card,
            document: MarkdownDocumentFfi(blocks: blocks, truncated: false, blankLinesBefore: Data())
        )

        #expect(built.imageItems.count == NostrEventReaderDocument.maxReaderImages)
        #expect(built.imageItems.first?.url.absoluteString == "https://cdn.example.com/body-1.png")
        #expect(built.imageItems.last?.url.absoluteString == coverURL)
        #expect(built.imageItems.last?.altText == "Table Cover")
        #expect(!built.imageItems.contains { $0.url.absoluteString == "https://cdn.example.com/overflow-table-33.png" })
        let tableRowImages = built.items.compactMap { item -> [NostrReaderImageItem]? in
            guard case .tableRow(let row) = item else { return nil }
            return row.cells.flatMap { cell in
                cell.segments.compactMap { segment in
                    if case .image(let img) = segment { return img }
                    return nil
                }
            }
        }.flatMap { $0 }
        #expect(tableRowImages.contains { $0.url.absoluteString == coverURL })
    }

    @Test func imageTableRowPreservesEmptyCellsAndColumnPositions() throws {
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", "empty-table-cells"], ["title", "Sparse Table"]],
            content: "Table"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .table(
                    alignments: [.none, .none, .none],
                    header: [
                        MarkdownTableCellFfi(inlines: [.text(content: "Col A")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Col B")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Col C")]),
                    ],
                    rows: [
                        [
                            MarkdownTableCellFfi(inlines: []),
                            MarkdownTableCellFfi(inlines: [
                                .image(
                                    dest: "https://cdn.example.com/col-b.png",
                                    title: nil,
                                    alt: [.text(content: "Col B Image")],
                                    classification: .web
                                ),
                            ]),
                            MarkdownTableCellFfi(inlines: [.text(content: "Col C Value")]),
                        ],
                    ]
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let built = NostrEventReaderDocument.build(for: card, document: doc)
        let tableRows = built.items.compactMap { item -> NostrReaderTableRowItem? in
            if case .tableRow(let row) = item { return row }
            return nil
        }
        let row = try #require(tableRows.first)
        #expect(row.cells.count == 3)
        #expect(row.cells[0].segments.isEmpty)
        #expect(row.cells[1].segments.count == 1)
        if case .image(let img) = row.cells[1].segments[0] {
            #expect(img.altText == "Col B Image")
        } else {
            Issue.record("Expected column 1 to keep the image cell")
        }
        #expect(row.cells[2].segments.count == 1)
    }

    @Test func summaryExtractionRemainsBoundedOnMalformedMarkdownInput() throws {
        let validJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", "clean-summary"], ["title", "Clean"]],
            content: "![Hero](https://cdn.example.com/hero.png) First readable paragraph."
        )
        let validCard = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: validJSON)))
        #expect(validCard.summary == "First readable paragraph.")

        let malformedBody = String(repeating: "![unclosed ", count: 10_000) + "Final text"
        let malformedJSON = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", "malformed-summary"], ["title", "Malformed"]],
            content: malformedBody
        )
        let malformedCard = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: malformedJSON)))
        let summary = try #require(malformedCard.summary)
        #expect(!summary.isEmpty)
        #expect(summary.count <= NostrPublicEventCardModel.maxSummaryLength)
    }

    @Test func mixedCaseReferenceInCodeBlockDoesNotInvalidateValidReferenceOutside() throws {
        let validNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let mixedCaseNote = "Note" + validNote.dropFirst(4)
        let plaintext = "```\nnostr:\(mixedCaseNote)\n```\n\nCheck nostr:\(validNote)"
        let entity = MarkdownNostrEntityFfi(hrp: .note, bech32: validNote)
        let doc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: "nostr:\(mixedCaseNote)"),
                .paragraph(inlines: [.text(content: "Check "), .nostrUri(entity: entity)]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let extracted = NostrPublicEventReference.extract(from: doc, plaintext: plaintext)
        #expect(extracted.count == 1)
        #expect(extracted[0].isValid)
        #expect(extracted[0].authoredReference == "nostr:\(validNote)")
    }

    @Test func repeatedMixedCaseAndValidReferencesRecoverAuthoredFormInSinglePass() throws {
        let validNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let mixedCaseNote = "Note" + validNote.dropFirst(4)
        let uppercaseValid = validNote.uppercased()
        let mixedBlock = Array(repeating: "nostr:\(mixedCaseNote)", count: 120).joined(separator: " ")
        let validBlock = Array(repeating: "nostr:\(uppercaseValid)", count: 120).joined(separator: " ")
        let plaintext = "```\n\(mixedBlock)\n```\n\n\(validBlock)"
        let entity = MarkdownNostrEntityFfi(hrp: .note, bech32: validNote)
        let doc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: mixedBlock),
                .paragraph(inlines: Array(repeating: .nostrUri(entity: entity), count: 120)),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let extracted = NostrPublicEventReference.extract(from: doc, plaintext: plaintext)
        #expect(extracted.count == 1)
        #expect(extracted[0].isValid)
        #expect(extracted[0].authoredReference == "nostr:\(uppercaseValid)")
    }

    @Test func codeBlockNoteDoesNotOverwriteNeventAuthoredReferenceForSameEvent() async throws {
        let note = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let nevent = try #require(
            NostrPublicEventReference.encodeNevent(
                eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex,
                authorPubkeyHex: NostrPublicEventTestFixtures.sampleAuthorHex,
                kind: 1,
                relays: ["wss://relay.hints.example.com"]
            )
        )
        let authoredNevent = "nostr:\(nevent.uppercased())"
        let plaintext = "```\nnostr:\(note)\n```\n\nRead \(authoredNevent)"
        let entity = MarkdownNostrEntityFfi(hrp: .nevent, bech32: nevent)
        let doc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: "nostr:\(note)"),
                .paragraph(inlines: [.text(content: "Read "), .nostrUri(entity: entity)]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let extracted = NostrPublicEventReference.extract(from: doc, plaintext: plaintext)
        #expect(extracted.count == 1)
        let ref = try #require(extracted.first)
        #expect(ref.isValid)
        #expect(ref.kind == .nevent)
        #expect(ref.bech32 == nevent)
        #expect(ref.authorPubkeyHex == NostrPublicEventTestFixtures.sampleAuthorHex)
        #expect(ref.authoredReference == authoredNevent)

        // Verify the resolver receives the exact nevent authored reference (with relay hints), not the code-block note.
        let cachedRefs = Mutex<[String]>([])
        let resolvedRefs = Mutex<[String]>([])
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 1,
            tags: [],
            content: "Nevent payload"
        )
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                cachedRefs.withLock { $0.append(contentsOf: refs) }
                return refs.map { PublicEventPreviewFfi(reference: $0, state: .missing, eventJson: nil, fetchedAt: nil) }
            },
            resolveRemote: { _, ref in
                resolvedRefs.withLock { $0.append(ref) }
                return PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
            }
        )
        store.resolveIfNeeded(
            references: extracted,
            accountRef: "account-a",
            accountScope: "account-a",
            runtimeGeneration: 1,
            client: nil
        )
        await store.drainInFlightTasks()
        #expect(cachedRefs.withLock { $0 } == [authoredNevent])
        #expect(resolvedRefs.withLock { $0 } == [authoredNevent])
    }

    @Test func naddrWithDifferentRelayHintsPreservesOutsideEncodingAndDeduplicatesCards() throws {
        let naddrRelayA = try #require(
            NostrPublicEventReference.encodeNaddr(
                identifier: NostrPublicEventTestFixtures.sampleSlug,
                authorPubkeyHex: NostrPublicEventTestFixtures.sampleAuthorHex,
                kind: 30_023,
                relays: ["wss://relay-a.example.com"]
            )
        )
        let naddrRelayB = try #require(
            NostrPublicEventReference.encodeNaddr(
                identifier: NostrPublicEventTestFixtures.sampleSlug,
                authorPubkeyHex: NostrPublicEventTestFixtures.sampleAuthorHex,
                kind: 30_023,
                relays: ["wss://relay-b.example.com"]
            )
        )
        #expect(naddrRelayA != naddrRelayB)

        // 1. Code block has relay-A naddr, normal text has relay-B naddr -> must preserve relay-B naddr.
        let codeThenTextPlaintext = "```\nnostr:\(naddrRelayA)\n```\n\nCheck nostr:\(naddrRelayB)"
        let codeThenTextDoc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: "nostr:\(naddrRelayA)"),
                .paragraph(inlines: [
                    .text(content: "Check "),
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .naddr, bech32: naddrRelayB)),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let extractedFromText = NostrPublicEventReference.extract(from: codeThenTextDoc, plaintext: codeThenTextPlaintext)
        #expect(extractedFromText.count == 1)
        #expect(extractedFromText[0].bech32 == naddrRelayB)
        #expect(extractedFromText[0].authoredReference == "nostr:\(naddrRelayB)")

        // 2. Two naddr variants in normal text share stableId -> card deduplication keeps the first authored variant.
        let bothInTextPlaintext = "First nostr:\(naddrRelayA) and second nostr:\(naddrRelayB)"
        let bothInTextDoc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .text(content: "First "),
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .naddr, bech32: naddrRelayA)),
                    .text(content: " and second "),
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .naddr, bech32: naddrRelayB)),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let deduplicated = NostrPublicEventReference.extract(from: bothInTextDoc, plaintext: bothInTextPlaintext)
        #expect(deduplicated.count == 1)
        #expect(deduplicated[0].bech32 == naddrRelayA)
        #expect(deduplicated[0].authoredReference == "nostr:\(naddrRelayA)")
    }

    @Test func invalidReferencesInSkippedMarkdownStayIgnoredWhileOutsideInvalidIsPreserved() throws {
        let invalidInCode = "nostr:note1invalidchecksum000000000000000000000000"
        let invalidOutside = "nostr:note1badoutsidechecksum000000000000000000000"
        let plaintext = "```\n\(invalidInCode)\n```\n`\(invalidInCode)`\n\nBad \(invalidOutside)"
        let doc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: invalidInCode),
                .paragraph(inlines: [
                    .code(content: invalidInCode),
                    .softBreak,
                    .text(content: "Bad \(invalidOutside)"),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let extracted = NostrPublicEventReference.extract(from: doc, plaintext: plaintext)
        #expect(extracted.count == 1)
        #expect(!extracted[0].isValid)
        #expect(extracted[0].authoredReference == invalidOutside)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func realMarkdownParserRecoversVisibleReferenceSpellingInsteadOfFencedOrInlineCodeExample() async throws {
        let lowerNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let upperNote = lowerNote.uppercased()

        try await withTestClient { client in
            // 1. Valid uppercase example in fenced + inline code before visible lowercase reference ->
            //    must recover the visible lowercase spelling, never the skipped code spelling.
            let upperExampleThenLowerVisible = """
            ```
            NOSTR:\(upperNote)
            ```
            `NOSTR:\(upperNote)`

            Check nostr:\(lowerNote)
            """
            let doc1 = try await client.marmot.parseMarkdown(text: upperExampleThenLowerVisible)
            let extracted1 = NostrPublicEventReference.extract(from: doc1, plaintext: upperExampleThenLowerVisible)
            #expect(extracted1.count == 1)
            #expect(extracted1[0].isValid)
            #expect(extracted1[0].authoredReference == "nostr:\(lowerNote)")

            // 2. Valid lowercase example in fenced code before visible uppercase reference ->
            //    must recover the visible uppercase spelling.
            let lowerExampleThenUpperVisible = """
            ```
            nostr:\(lowerNote)
            ```

            Check NOSTR:\(upperNote)
            """
            let doc2 = try await client.marmot.parseMarkdown(text: lowerExampleThenUpperVisible)
            let extracted2 = NostrPublicEventReference.extract(from: doc2, plaintext: lowerExampleThenUpperVisible)
            #expect(extracted2.count == 1)
            #expect(extracted2[0].isValid)
            #expect(extracted2[0].authoredReference == "NOSTR:\(upperNote)")
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func realMarkdownParserRecoversVisibleSpellingPastLinkTitleAndReferenceLinkDefinitions() async throws {
        let lowerNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let upperNote = lowerNote.uppercased()

        func containsEmittedNostrEntity(_ blocks: [MarkdownBlockFfi], bech32: String) -> Bool {
            func walkInlines(_ inlines: [MarkdownInlineFfi]) -> Bool {
                for inline in inlines {
                    switch inline {
                    case .nostrUri(let entity), .nostrMention(let entity):
                        if entity.bech32 == bech32 { return true }
                    case .emph(let children), .strong(let children), .strikethrough(let children):
                        if walkInlines(children) { return true }
                    case .text, .code, .math, .link, .image, .autolink, .softBreak, .hardBreak, .timestamp:
                        break
                    }
                }
                return false
            }
            for block in blocks {
                switch block {
                case .paragraph(let inlines), .heading(_, let inlines):
                    if walkInlines(inlines) { return true }
                case .blockQuote(let inner, _):
                    if containsEmittedNostrEntity(inner, bech32: bech32) { return true }
                case .listBlock(_, _, let items):
                    if items.contains(where: { containsEmittedNostrEntity($0.blocks, bech32: bech32) }) {
                        return true
                    }
                case .details(let summary, _, let body, _):
                    if walkInlines(summary) || containsEmittedNostrEntity(body, bech32: bech32) { return true }
                case .table, .codeBlock, .mathBlock, .thematicBreak:
                    break
                }
            }
            return false
        }

        try await withTestClient { client in
            // 1. Inline link whose title holds a valid uppercase URI above a visible lowercase URI.
            let linkTitleThenVisible = """
            [label](https://example.com "NOSTR:\(upperNote)")

            nostr:\(lowerNote)
            """
            let doc1 = try await client.marmot.parseMarkdown(text: linkTitleThenVisible)
            #expect(containsEmittedNostrEntity(doc1.blocks, bech32: lowerNote))
            let extracted1 = NostrPublicEventReference.extract(from: doc1, plaintext: linkTitleThenVisible)
            #expect(extracted1.count == 1)
            #expect(extracted1[0].isValid)
            #expect(extracted1[0].authoredReference == "nostr:\(lowerNote)")

            // 2. Reference link above visible lowercase URI, definition below, and uppercase URI in fence below.
            let refLinkAboveDefBelowAndFence = """
            [click][ref]

            nostr:\(lowerNote)

            [ref]: https://example.com/unique-dest

            ```
            NOSTR:\(upperNote)
            ```
            """
            let doc2 = try await client.marmot.parseMarkdown(text: refLinkAboveDefBelowAndFence)
            #expect(containsEmittedNostrEntity(doc2.blocks, bech32: lowerNote))
            let extracted2 = NostrPublicEventReference.extract(from: doc2, plaintext: refLinkAboveDefBelowAndFence)
            #expect(extracted2.count == 1)
            #expect(extracted2[0].isValid)
            #expect(extracted2[0].authoredReference == "nostr:\(lowerNote)")

            // 3. Unused reference link definition with uppercase URI in title above visible lowercase URI.
            let refDefTitleAboveVisible = """
            [unused]: https://example.com "NOSTR:\(upperNote)"

            nostr:\(lowerNote)
            """
            let doc3 = try await client.marmot.parseMarkdown(text: refDefTitleAboveVisible)
            #expect(containsEmittedNostrEntity(doc3.blocks, bech32: lowerNote))
            let extracted3 = NostrPublicEventReference.extract(from: doc3, plaintext: refDefTitleAboveVisible)
            #expect(extracted3.count == 1)
            #expect(extracted3[0].isValid)
            #expect(extracted3[0].authoredReference == "nostr:\(lowerNote)")

            // 4. Image with uppercase URI in title above visible lowercase URI.
            let imageTitleThenVisible = """
            ![alt](https://example.com/image.png "NOSTR:\(upperNote)")

            nostr:\(lowerNote)
            """
            let doc4 = try await client.marmot.parseMarkdown(text: imageTitleThenVisible)
            #expect(containsEmittedNostrEntity(doc4.blocks, bech32: lowerNote))
            let extracted4 = NostrPublicEventReference.extract(from: doc4, plaintext: imageTitleThenVisible)
            #expect(extracted4.count == 1)
            #expect(extracted4[0].isValid)
            #expect(extracted4[0].authoredReference == "nostr:\(lowerNote)")

            // 5. Literal square brackets around a visible lowercase URI (not a link) after an
            //    uppercase fenced example must still emit `.nostrUri` and recover the lowercase spelling.
            let literalBrackets = """
            ```
            NOSTR:\(upperNote)
            ```

            Check [ nostr:\(lowerNote) ]
            """
            let doc5 = try await client.marmot.parseMarkdown(text: literalBrackets)
            #expect(containsEmittedNostrEntity(doc5.blocks, bech32: lowerNote))
            let extracted5 = NostrPublicEventReference.extract(from: doc5, plaintext: literalBrackets)
            #expect(extracted5.count == 1)
            #expect(extracted5[0].isValid)
            #expect(extracted5[0].authoredReference == "nostr:\(lowerNote)")
        }
    }
}
