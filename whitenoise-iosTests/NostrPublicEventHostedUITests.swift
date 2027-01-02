import Foundation
import MarmotKit
import SwiftUI
import Synchronization
import Testing
import UIKit
@testable import whitenoise_ios

@Suite(.serialized)
@MainActor
struct NostrPublicEventHostedUITests {
    @Test func endToEndMultiImageArticleCardOpensReaderAndLoadsImagesAfterSingleTap() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let coverURL = "https://cdn.example.com/cover.png"
        let bodyImageURLs = (1...8).map { "https://cdn.example.com/inline-\($0).png" }
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [
                ["d", NostrPublicEventTestFixtures.sampleSlug],
                ["title", "White Noise in 2026, in your words"],
                ["summary", "Eight diagrams interleaved with prose."],
                ["image", coverURL],
            ],
            content: "Full article body"
        )
        let articleMarkdown = NostrPublicEventTestFixtures.makeArticleDocumentWithEightInlineImages(
            coverURL: coverURL,
            bodyImageURLs: bodyImageURLs
        )
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: json, fetchedAt: 500) }
            },
            resolveRemote: { _, ref in
                PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
            }
        )
        let fetchCount = Mutex(0)
        let copiedReferences = Mutex<[String]>([])
        let isolatedCache = NostrReaderImageCache()
        let pngData = NostrPublicEventTestFixtures.validPNGData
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
                accountIdHex: NostrPublicEventTestFixtures.sampleAuthorHex,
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
            let onCopyReference: (String) -> Void
            @State private var presented: NostrPresentedEvent?

            var body: some View {
                VStack {
                    NostrEventPreviewCardsSection(
                        references: [reference],
                        isFromMe: false,
                        storeOverride: store,
                        authorDisplayNameOverride: { _ in "Alice" },
                        onCopyReferenceOverride: onCopyReference,
                        onOpenEvent: { presented = $0 }
                    )
                }
                .padding()
                .sheet(item: $presented) { event in
                    NostrEventReaderView(
                        reference: event.reference,
                        card: event.card,
                        accountScope: event.accountScope,
                        preparsedDocument: markdown,
                        imageSessionOverride: imageSession,
                        authorDisplayNameOverride: { _ in "Alice" }
                    )
                }
            }
        }

        let controller = NostrPublicEventTestFixtures.host(
            Harness(
                reference: reference,
                store: store,
                markdown: articleMarkdown,
                imageSession: imageSession,
                onCopyReference: { ref in copiedReferences.withLock { $0.append(ref) } }
            ),
            state: state
        )

        try await withHostedWindow(controller) { window in
            // Copy button forwards the complete original reference without mutating the shared system pasteboard.
            try await press(L10n.string("Copy reference"), in: window)
            #expect(copiedReferences.withLock { $0 } == [naddr])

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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imageURL = "https://cdn.example.com/single-figure.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Single Figure Essay"]],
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
        let pngData = NostrPublicEventTestFixtures.validPNGData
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
            preparsedDocument: doc,
            imageSessionOverride: imageSession,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imageURL = "https://cdn.example.com/retry-figure.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Offline Retry Essay"]],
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
        let pngData = NostrPublicEventTestFixtures.validPNGData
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
            preparsedDocument: doc,
            imageSessionOverride: imageSession,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        let retryLabel = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Retry Figure")
        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Accessible Article"]],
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

            try await withHostedWindow(NostrPublicEventTestFixtures.host(view, state: state), style: style) { window in
                let label = "\(L10n.string("Nostr Article")), Accessible Article, Alice"
                try await eventually {
                    window.layoutIfNeeded()
                    guard let element = accessibilityElement(labeled: label, in: window) else { return false }
                    return element.accessibilityFrame.height >= 44 && element.accessibilityFrame.width > 0
                }
            }
        }
    }

    @Test func endToEndFullscreenPresentationPreservesImageSessionForSubsequentLoadsAndRetry() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let firstURL = "https://cdn.example.com/fs-first.png"
        let secondURL = "https://cdn.example.com/fs-second.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Fullscreen Continuity"]],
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
        let pngData = NostrPublicEventTestFixtures.validPNGData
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
            preparsedDocument: doc,
            imageSessionOverride: imageSession,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        let secondRetryLabel = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Second Photo")
        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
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

            let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
            let reference = try #require(NostrPublicEventReference.parse(naddr))
            let imageURL = "https://cdn.example.com/bg-keep.png"
            let json = try NostrPublicEventTestFixtures.makeEventJSON(
                kind: 30_023,
                tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Resume Safe Article"]],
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
            let pngData = NostrPublicEventTestFixtures.validPNGData
            let imageSession = NostrReaderImageSession(
                accountScope: account.accountIdHex,
                cache: NostrReaderImageCache(),
                fetchImage: { _ in pngData }
            )

            struct SheetHost: View {
                let reference: NostrPublicEventReference
                let card: NostrPublicEventCardModel
                let accountScope: String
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
                                preparsedDocument: doc,
                                imageSessionOverride: imageSession,
                                authorDisplayNameOverride: { _ in "Alice" }
                            )
                        }
                }
            }

            let initialGeneration = state.runtimeGeneration
            let controller = NostrPublicEventTestFixtures.host(
                SheetHost(
                    reference: reference,
                    card: card,
                    accountScope: account.accountIdHex,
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

    @Test func readerRefreshesRelativeMarkdownTimestamps() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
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
            event: try #require(
                NostrPublicEvent.decode(
                    from: try NostrPublicEventTestFixtures.makeEventJSON(
                        kind: 30_023, tags: [["title", "Event"]], content: ""
                    )
                )
            )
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
            preparsedDocument: doc,
            authorDisplayNameOverride: { _ in "Alice" },
            localeOverride: Locale(identifier: "en_US"),
            timestampNowOverride: { nowBox.withLock { $0 } }
        )

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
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

    @Test func endToEndFailedImagesPreserveAltTextAndDistinctRetryLabels() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let firstURL = "https://cdn.example.com/fail-arch.png"
        let secondURL = "https://cdn.example.com/fail-latency.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Failed Alt Test"]], content: "Body"
        )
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
        let pngData = NostrPublicEventTestFixtures.validPNGData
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
            preparsedDocument: doc,
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        let archRetry = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Architecture Diagram")
        let latencyRetry = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Latency Chart")
        #expect(archRetry != latencyRetry)

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imgURL = "https://cdn.example.com/linked-chart.png"
        let destURL = try #require(URL(string: "https://report.example.com/2026"))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Linked Image Post"]], content: "Body"
        )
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
        let pngData = NostrPublicEventTestFixtures.validPNGData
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
            preparsedDocument: doc,
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" },
            onOpenExternalURLOverride: { url in openedURLs.withLock { $0.append(url) } }
        )

        let linkActionLabel = NostrReaderImageSlotView.openLinkAccessibilityLabel(for: destURL)
        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
            // Safe link action is accessible with a >= 44pt touch target and routes through confirmation sheet.
            try await eventually {
                window.layoutIfNeeded()
                guard let el = accessibilityElement(labeled: linkActionLabel, in: window) else { return false }
                return el.accessibilityFrame.height >= 44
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
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let imgURL = try #require(URL(string: "https://cdn.example.com/swipe-dismiss.png"))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023, tags: [["title", "Swipe Dismiss"]], content: "Body"
        )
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
        let pngData = NostrPublicEventTestFixtures.validPNGData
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

            var body: some View {
                Color.clear
                    .sheet(isPresented: $hostState.isPresented) {
                        NostrEventReaderView(
                            reference: reference,
                            card: card,
                            accountScope: "account-a",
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
            session: session
        )
        try await withHostedWindow(NostrPublicEventTestFixtures.host(view, state: state)) { window in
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
            #expect(authorButton.accessibilityFrame.height >= 44)
            #expect(authorButton.accessibilityActivate() == true)
            try await eventually {
                sheetView.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Close"), in: sheetView) == nil
            }

            // Dismiss the reader sheet (like a swipe-down) while the author profile is still pushed,
            // and wait for SwiftUI's `onDisappear` teardown to invalidate the image session.
            hostState.isPresented = false
            try await eventually {
                window.rootViewController?.presentedViewController == nil && !session.isActive
            }

            // Release the in-flight download and drain with bounded timeout: late completion must be rejected and not cached.
            fetchRelease.signal()
            try await NostrPublicEventTestFixtures.drainWithTimeout { await session.drainInFlightTasks() }
            #expect(cache.image(for: imgURL, accountScope: "account-a") == nil)
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func hoistedReaderSurvivesAttachmentPresentationRefreshAndSameAccountRuntimeRebuild() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Hoisted Reader Article"]],
            content: "Persistent reader paragraph"
        )
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: json, fetchedAt: 500) }
            },
            resolveRemote: { _, ref in
                PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
            }
        )

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NostrHoistedReader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let initialClient = try MarmotClient(rootPath: tmpRoot.path, relayUrls: MarmotClient.unreachableTestRelays)
        try await initialClient.startRuntime()
        let account = try await initialClient.marmot.createIdentityWithProfile(
            defaultRelays: MarmotClient.unreachableTestRelays,
            bootstrapRelays: MarmotClient.unreachableTestRelays
        ).account
        let groupID = try await initialClient.createGroupWithOptionsDetailed(
            accountRef: account.label,
            name: "Nostr Hoist Chat",
            memberRefs: [],
            options: CreateGroupOptionsFfi(description: nil, initialImage: nil, disappearingMessageSecs: 0)
        ).requireCreated().groupIdHex

        let state = AppState.test(
            client: initialClient,
            nostrPublicEventStore: store,
            runtimeClientFactory: { _, relayUrls, cursorPersistence, telemetryConfig in
                try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: tmpRoot.path,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            }
        )
        state.setAppSceneActive(true)
        state.setPhase(.ready)
        state.accountStore.accounts = [account]
        state.activeAccountRef = account.label

        let defaults = IsolatedAccountDefaults.make()

        _ = try await ComposerMarmotCalls.live.sendText(state, account.label, groupID, naddr, UUID().uuidString)

        let rootView = NavigationStack {
            ConversationView(
                chat: group(name: "Nostr Hoist Chat", id: groupID),
                accountRef: account.label,
                initialAppState: state
            )
        }
        .environment(state)
        .environment(state.toastState)
        .environment(state.navigation)
        .environment(AppAppearanceStore(defaults: defaults, themeApplier: { _ in }))
        .environment(ConversationSpeech())

        do {
            try await withHostedWindow(UIHostingController(rootView: rootView)) { window in
                // Wait for the real ConversationView timeline row to render the loaded Nostr preview card.
                var cardElement: NSObject?
                try await eventually {
                    window.layoutIfNeeded()
                    cardElement = accessibilityElementContaining("Hoisted Reader Article", in: window)
                    return cardElement != nil
                }
                let cardLabel = try #require(cardElement?.accessibilityLabel)
                try await press(cardLabel, in: window)

                // Wait for ConversationView's production sheet to open NostrEventReaderView and parse via MDK.
                try await eventually {
                    guard let sheetView = window.rootViewController?.presentedViewController?.view else { return false }
                    sheetView.layoutIfNeeded()
                    return accessibilityElement(labeled: "Persistent reader paragraph", in: sheetView) != nil
                }

                // Trigger attachment presentation revision bumps that replace the underlying timeline row view.
                AttachmentPresentationState.shared.invalidate()
                AttachmentPresentationState.shared.invalidate()
                await Task.yield()

                // Trigger a real same-account runtime suspension & foreground rebuild (bumps runtimeGeneration).
                let previousGen = state.runtimeGeneration
                await state.startRuntimeSuspension().value
                await state.startForegroundActivation().value
                #expect(state.runtimeGeneration > previousGen)

                // Production hoisted reader must remain presented with its content intact across both events.
                let sheetView = try #require(window.rootViewController?.presentedViewController?.view)
                sheetView.layoutIfNeeded()
                #expect(accessibilityElement(labeled: "Persistent reader paragraph", in: sheetView) != nil)

                // Switching active account must dismiss the reader sheet.
                state.activeAccountRef = nil
                try await eventually {
                    window.rootViewController?.presentedViewController == nil
                }
            }
            await state.startRuntimeSuspension().value
        } catch {
            await state.startRuntimeSuspension().value
            throw error
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func readerKeepsLoadingStateWhileClientIsNilDuringReconnectAndParsesOnRecovery() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let rawBody = "## Reconnect Heading\n\nParsed after recovery."
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Reconnect Article"]],
            content: rawBody
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))

        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("NostrReconnectReader-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        // Start with client == nil (simulating runtime suspended/reconnecting).
        let state = AppState.test(
            client: nil,
            runtimeClientFactory: { _, relayUrls, cursorPersistence, telemetryConfig in
                try await RuntimeLifecycle.defaultRuntimeClientFactory(
                    rootPath: tmpRoot.path,
                    relayUrls: relayUrls,
                    cursorPersistence: cursorPersistence,
                    telemetryConfig: telemetryConfig
                )
            }
        )
        state.setAppSceneActive(true)

        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            authorDisplayNameOverride: { _ in "Alice" }
        )

        do {
            try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
                // With appState.client == nil, reader stays in loading state and NEVER flashes raw Markdown.
                try await eventually {
                    window.layoutIfNeeded()
                    return accessibilityElement(labeled: L10n.string("Loading Nostr post…"), in: window) != nil
                }
                #expect(accessibilityElement(labeled: rawBody, in: window) == nil)
                #expect(accessibilityElementContaining("## Reconnect Heading", in: window) == nil)

                // Bring the live runtime online: reader automatically parses through MDK and displays formatted content.
                await state.bootstrap()
                #expect(state.client != nil)
                try await eventually {
                    window.layoutIfNeeded()
                    return accessibilityElementContaining("Reconnect Heading", in: window) != nil
                        && accessibilityElement(labeled: L10n.string("Loading Nostr post…"), in: window) == nil
                }
                #expect(accessibilityElementContaining("## Reconnect Heading", in: window) == nil)
            }
            await state.startRuntimeSuspension().value
        } catch {
            await state.startRuntimeSuspension().value
            throw error
        }
    }

    @Test func actionControlsHaveMinimum44ptTouchTargetsAndNonToolbarChrome() async throws {
        #expect(WNButton.Metrics.drawsOwnSurface(emphasis: .primary, size: .standard))
        #expect(WNButton.Metrics.drawsOwnSurface(emphasis: .secondary, size: .standard))

        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Touch Targets"]],
            content: "Body"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let state = AppState.test()

        // 1. Multi-image banner "Load images" button >= 44pt
        let twoImageDoc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [.image(dest: "https://cdn.example.com/1.png", title: nil, alt: [.text(content: "One")], classification: .web)]),
                .paragraph(inlines: [.image(dest: "https://cdn.example.com/2.png", title: nil, alt: [.text(content: "Two")], classification: .web)]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let multiReader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            preparsedDocument: twoImageDoc,
            imageSessionOverride: NostrReaderImageSession(accountScope: "account-a", cache: NostrReaderImageCache(), fetchImage: { _ in Data() }),
            authorDisplayNameOverride: { _ in "Alice" }
        )
        try await withHostedWindow(NostrPublicEventTestFixtures.host(multiReader, state: state)) { window in
            var button: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                button = accessibilityElement(labeled: L10n.string("Load images"), in: window)
                return button != nil && (button?.accessibilityFrame.height ?? 0) > 0
            }
            let frame = try #require(button).accessibilityFrame
            #expect(frame.height >= 44)
            #expect(frame.width >= 44)
        }

        // 2. Single-image "View image" button >= 44pt
        let singleImageDoc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [.image(dest: "https://cdn.example.com/1.png", title: nil, alt: [.text(content: "Single")], classification: .web)]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let singleReader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            preparsedDocument: singleImageDoc,
            imageSessionOverride: NostrReaderImageSession(accountScope: "account-a", cache: NostrReaderImageCache(), fetchImage: { _ in Data() }),
            authorDisplayNameOverride: { _ in "Alice" }
        )
        try await withHostedWindow(NostrPublicEventTestFixtures.host(singleReader, state: state)) { window in
            var button: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                button = accessibilityElement(labeled: L10n.string("View image"), in: window)
                return button != nil && (button?.accessibilityFrame.height ?? 0) > 0
            }
            let frame = try #require(button).accessibilityFrame
            #expect(frame.height >= 44)
            #expect(frame.width >= 44)
        }

        // 3. Failed reader image "Retry" button >= 44pt
        let failedSession = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { _ in throw URLError(.notConnectedToInternet) }
        )
        failedSession.grantConsent()
        let failedReader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            preparsedDocument: singleImageDoc,
            imageSessionOverride: failedSession,
            authorDisplayNameOverride: { _ in "Alice" }
        )
        try await withHostedWindow(NostrPublicEventTestFixtures.host(failedReader, state: state)) { window in
            let expectedLabel = NostrReaderImageSlotView.retryAccessibilityLabel(for: "Single")
            var button: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                button = accessibilityElement(labeled: expectedLabel, in: window)
                return button != nil && (button?.accessibilityFrame.height ?? 0) > 0
            }
            let frame = try #require(button).accessibilityFrame
            #expect(frame.height >= 44)
            #expect(frame.width >= 44)
        }

        // 4. Failed preview card "Retry" button >= 44pt (both received and sent, light and dark)
        for isFromMe in [false, true] {
            for style in [UIUserInterfaceStyle.light, UIUserInterfaceStyle.dark] {
                let retried = Mutex(0)
                let failedCard = NostrEventPreviewCard(
                    reference: reference,
                    state: .failed,
                    isFromMe: isFromMe,
                    authorDisplayName: { _ in "Alice" },
                    onOpen: nil,
                    onRetry: { retried.withLock { $0 += 1 } }
                )
                .padding()
                .background(MessageBubblePalette.background(isFromMe: isFromMe))
                try await withHostedWindow(
                    NostrPublicEventTestFixtures.host(failedCard, state: state),
                    style: style
                ) { window in
                    var button: NSObject?
                    try await eventually {
                        window.layoutIfNeeded()
                        button = accessibilityElement(labeled: L10n.string("Retry"), in: window)
                        return button != nil && (button?.accessibilityFrame.height ?? 0) > 0
                    }
                    let frame = try #require(button).accessibilityFrame
                    #expect(frame.height >= 44)
                    #expect(frame.width >= 44)
                    try await press(L10n.string("Retry"), in: window)
                    #expect(retried.withLock { $0 } == 1)
                }
            }
        }
    }

    @Test func loadedCardWithoutOpenHandlerIsNonInteractiveAndAttachmentCaptionRendersNostrCard() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Non-Interactive Card"]],
            content: "Body"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let state = AppState.test()
        let copied = Mutex<[String]>([])

        // Card with onOpen == nil must NOT advertise button trait or "Opens Nostr post" hint.
        let inertCard = NostrEventPreviewCard(
            reference: reference,
            state: .loaded(card),
            isFromMe: false,
            authorDisplayName: { _ in "Alice" },
            onOpen: nil,
            onRetry: {},
            onCopyReference: { ref in copied.withLock { $0.append(ref) } }
        )
        .padding()

        try await withHostedWindow(NostrPublicEventTestFixtures.host(inertCard, state: state)) { window in
            let expectedLabel = "\(L10n.string("Nostr Article")), Non-Interactive Card, Alice"
            var element: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                element = accessibilityElement(labeled: expectedLabel, in: window)
                return element != nil
            }
            let cardElement = try #require(element)
            #expect(!cardElement.accessibilityTraits.contains(.button))
            #expect(cardElement.accessibilityHint != L10n.string("Opens Nostr post"))

            // Copy button stays interactive.
            try await press(L10n.string("Copy reference"), in: window)
            #expect(copied.withLock { $0 } == [naddr])
        }

        // Media message with caption containing a Nostr reference renders the native preview card.
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: json, fetchedAt: 500) }
            },
            resolveRemote: { _, ref in
                PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
            }
        )
        let mediaState = AppState.test(nostrPublicEventStore: store)
        mediaState.accountStore.accounts = [
            AccountSummaryFfi(
                label: "alice",
                accountIdHex: NostrPublicEventTestFixtures.sampleAuthorHex,
                localSigning: true,
                externalSigning: false,
                signedOut: false,
                running: true,
                unlinked: false
            ),
        ]
        mediaState.activeAccountRef = "alice"

        let captionRecord = AppMessageRecordFfi(
            messageIdHex: String(repeating: "1", count: 64),
            direction: "incoming",
            groupIdHex: String(repeating: "2", count: 64),
            sender: NostrPublicEventTestFixtures.sampleAuthorHex,
            plaintext: "Photo caption \(naddr)",
            contentTokens: MarkdownDocumentFfi(
                blocks: [.paragraph(inlines: [.text(content: "Photo caption \(naddr)")])],
                truncated: false,
                blankLinesBefore: Data()
            ),
            kind: MessageSemantics.kindChat,
            tags: [],
            recordedAt: 1_700_000_000,
            receivedAt: 1_700_000_000
        )
        let mediaItem = MessageMediaAttachment(
            id: "att-1",
            reference: nil,
            fileName: "notes.txt",
            mediaType: "text/plain",
            dim: nil,
            localData: nil
        )
        let openedEvents = Mutex<[NostrPresentedEvent]>([])
        let bubble = MessageBubble(
            record: captionRecord,
            status: .received,
            mediaItems: [mediaItem],
            onOpenNostrEvent: { event in openedEvents.withLock { $0.append(event) } }
        )
        .padding()

        try await withHostedWindow(NostrPublicEventTestFixtures.host(bubble, state: mediaState)) { window in
            var cardEl: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                cardEl = accessibilityElementContaining("Non-Interactive Card", in: window)
                return cardEl != nil
            }
            let label = try #require(cardEl?.accessibilityLabel)
            try await press(label, in: window)
            #expect(openedEvents.withLock { $0.count } == 1)
        }
    }

    @Test func readerRefreshesMentionDisplayNameOnProfileHydrationWithoutReparsing() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let mentionPubkey = String(repeating: "d", count: 64)
        let mentionNpub = try #require(IdentityPresentation.canonicalNpub(accountIdHex: mentionPubkey))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Mention Hydration"]],
            content: "Hello @\(mentionNpub)"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .text(content: "Hello "),
                    .nostrMention(entity: MarkdownNostrEntityFfi(
                        hrp: .npub,
                        bech32: mentionNpub
                    )),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let parseCount = Mutex(0)
        let hydratedName = Mutex<String?>(nil)
        let state = AppState.test()
        let session = NostrReaderImageSession(accountScope: "account-a", cache: NostrReaderImageCache(), fetchImage: { _ in Data() })
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            parseMarkdownOverride: { _ in
                parseCount.withLock { $0 += 1 }
                return doc
            },
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" },
            mentionDisplayNameOverride: { _ in
                hydratedName.withLock { $0 } ?? "npub1short"
            }
        )

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElementContaining("npub1short", in: window) != nil
            }
            #expect(parseCount.withLock { $0 } == 1)

            // Hydrate the mention profile and bump AppState.profileRefreshGeneration.
            hydratedName.withLock { $0 = "Satoshi" }
            state.noteProfileRefreshCompleted()

            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElementContaining("Satoshi", in: window) != nil
            }
            // Body was NOT reparsed and image session remained active.
            #expect(parseCount.withLock { $0 } == 1)
            #expect(session.isActive)
        }
    }

    @Test func readerTeardownClearsInjectedTimestampSchedulerCallbacks() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Timestamp Teardown"]],
            content: "Timestamped"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [.paragraph(inlines: [.timestamp(unixSeconds: 1_700_000_000, style: .relative)])],
            truncated: false,
            blankLinesBefore: Data()
        )
        let scheduler = RelativeTimestampRefreshScheduler(
            sleep: { _ in try await parkUntilCancelled() },
            now: { Date(timeIntervalSince1970: 1_700_000_030) }
        )
        let state = AppState.test()
        let hostState = SwipeDismissSheetHost()
        let timestampNowCalls = Mutex(0)

        struct TeardownHost: View {
            @Bindable var hostState: SwipeDismissSheetHost
            let reference: NostrPublicEventReference
            let card: NostrPublicEventCardModel
            let doc: MarkdownDocumentFfi
            let scheduler: RelativeTimestampRefreshScheduler
            let onTimestampNow: () -> Date

            var body: some View {
                Group {
                    if hostState.isPresented {
                        NostrEventReaderView(
                            reference: reference,
                            card: card,
                            accountScope: "account-a",
                            preparsedDocument: doc,
                            authorDisplayNameOverride: { _ in "Alice" },
                            timestampNowOverride: onTimestampNow,
                            timestampRefreshSchedulerOverride: scheduler
                        )
                    } else {
                        Text(verbatim: "Dismissed")
                    }
                }
            }
        }

        let controller = NostrPublicEventTestFixtures.host(
            TeardownHost(
                hostState: hostState,
                reference: reference,
                card: card,
                doc: doc,
                scheduler: scheduler,
                onTimestampNow: {
                    timestampNowCalls.withLock { $0 += 1 }
                    return Date(timeIntervalSince1970: 1_700_000_030)
                }
            ),
            state: state
        )

        try await withHostedWindow(controller) { window in
            try await eventually {
                window.layoutIfNeeded()
                return !scheduler.relativeUnixSeconds("reader").isEmpty
            }

            hostState.isPresented = false
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Dismissed", in: window) != nil
                    && scheduler.relativeUnixSeconds("reader").isEmpty
            }

            // Firing refreshRows after teardown must be a no-op (no stale tick / rebuild).
            let callsAfterTeardown = timestampNowCalls.withLock { $0 }
            scheduler.refreshRows(["reader"])
            await Task.yield()
            window.layoutIfNeeded()
            #expect(timestampNowCalls.withLock { $0 } == callsAfterTeardown)
        }

        // Also verify production `@State` scheduler (no override) and a loaded reader image
        // session deallocate cleanly after dismissal without a retain cycle.
        let imgURL = "https://cdn.example.com/dealloc-photo.png"
        let imgDoc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [.timestamp(unixSeconds: 1_700_000_000, style: .relative)]),
                .paragraph(inlines: [.image(dest: imgURL, title: nil, alt: [.text(content: "Dealloc Photo")], classification: .web)]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        @MainActor final class WeakImageBox {
            weak var image: UIImage?
        }
        let sessionOwnerHostState = SwipeDismissSheetHost()
        let pngData = NostrPublicEventTestFixtures.validPNGData
        weak var weakSession: NostrReaderImageSession?
        let loadedImageBox = WeakImageBox()

        struct OwnedReaderHost: View {
            @Bindable var hostState: SwipeDismissSheetHost
            let makeReader: () -> NostrEventReaderView

            var body: some View {
                Group {
                    if hostState.isPresented {
                        makeReader()
                    } else {
                        Text(verbatim: "Production Dismissed")
                    }
                }
            }
        }

        let prodController = NostrPublicEventTestFixtures.host(
            OwnedReaderHost(hostState: sessionOwnerHostState) {
                let cache = NostrReaderImageCache()
                let created = NostrReaderImageSession(
                    accountScope: "account-a",
                    cache: cache,
                    fetchImage: { _ in pngData },
                    decodeImage: { data, _, _ in
                        let decoded = UIImage(data: data)
                        await MainActor.run { loadedImageBox.image = decoded }
                        return decoded
                    }
                )
                weakSession = created
                return NostrEventReaderView(
                    reference: reference,
                    card: card,
                    accountScope: "account-a",
                    preparsedDocument: imgDoc,
                    imageSessionOverride: created,
                    authorDisplayNameOverride: { _ in "Alice" },
                    timestampNowOverride: { Date(timeIntervalSince1970: 1_700_000_030) }
                )
            },
            state: state
        )

        try await withHostedWindow(prodController) { window in
            try await press(L10n.string("View image"), in: window)
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Dealloc Photo", in: window) != nil
                    && loadedImageBox.image != nil
            }
            #expect(weakSession != nil)

            sessionOwnerHostState.isPresented = false
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Production Dismissed", in: window) != nil
                    && weakSession == nil
                    && loadedImageBox.image == nil
            }
        }
    }

    @Test func ownerDismissingReaderWhileFullscreenCoversItCancelsInFlightImageDownload() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let firstURL = "https://cdn.example.com/fs-cover-1.png"
        let secondURL = "https://cdn.example.com/fs-cover-2.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Fullscreen Dismiss"]],
            content: "Two images"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [
                .paragraph(inlines: [
                    .image(dest: firstURL, title: nil, alt: [.text(content: "First Fullscreen Image")], classification: .web),
                ]),
                .paragraph(inlines: [
                    .image(dest: secondURL, title: nil, alt: [.text(content: "Second Blocked Image")], classification: .web),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let pngData = NostrPublicEventTestFixtures.validPNGData
        let secondFetchStarted = TestLatch()
        let secondFetchCancelled = TestLatch()
        let state = AppState.test()
        let hostState = SwipeDismissSheetHost()
        weak var weakSession: NostrReaderImageSession?

        struct CoveredDismissHost: View {
            @Bindable var hostState: SwipeDismissSheetHost
            let makeReader: () -> NostrEventReaderView

            var body: some View {
                Group {
                    if hostState.isPresented {
                        makeReader()
                    } else {
                        Text(verbatim: "Owner Cleared Reader")
                    }
                }
            }
        }

        let controller = NostrPublicEventTestFixtures.host(
            CoveredDismissHost(hostState: hostState) {
                let session = NostrReaderImageSession(
                    accountScope: "account-a",
                    cache: NostrReaderImageCache(),
                    fetchImage: { url in
                        if url.absoluteString == firstURL {
                            return pngData
                        }
                        secondFetchStarted.signal()
                        do {
                            try await parkUntilCancelled()
                        } catch is CancellationError {
                            secondFetchCancelled.signal()
                            throw CancellationError()
                        }
                        return pngData
                    }
                )
                weakSession = session
                return NostrEventReaderView(
                    reference: reference,
                    card: card,
                    accountScope: "account-a",
                    preparsedDocument: doc,
                    imageSessionOverride: session,
                    authorDisplayNameOverride: { _ in "Alice" }
                )
            },
            state: state
        )

        try await withHostedWindow(controller) { window in
            try await press(L10n.string("Load images"), in: window)
            try await secondFetchStarted.wait()

            // Wait for the first image to load and open it fullscreen so `isTemporarilyCovered == true`.
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "First Fullscreen Image", in: window) != nil
            }
            try await press("First Fullscreen Image", in: window)
            try await eventually {
                window.layoutIfNeeded()
                return controller.presentedViewController != nil
            }

            // Owner removes the reader (as cross-chat navigation clearing `presentedNostrEvent` does)
            // while fullscreen is open and the second fetch is still blocked.
            hostState.isPresented = false
            try await secondFetchCancelled.wait()
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Owner Cleared Reader", in: window) != nil
                    && weakSession == nil
            }
        }
    }

    @Test func tallTableRowScrolledBeforeConsentDoesNotLoadOffscreenImageWhenConsentGranted() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let topURL = "https://cdn.example.com/preconsent-top.png"
        let bottomURL = "https://cdn.example.com/preconsent-bottom.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Pre-Consent Scroll"]],
            content: "Tall table"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let tallSpacer = Array(repeating: "Long paragraph filler line to push the second table image well below the viewport.", count: 80)
            .joined(separator: "\n\n")
        let doc = MarkdownDocumentFfi(
            blocks: [
                .table(
                    alignments: [.none, .none, .none],
                    header: [
                        MarkdownTableCellFfi(inlines: [.text(content: "Top")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Spacer")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Bottom")]),
                    ],
                    rows: [
                        [
                            MarkdownTableCellFfi(inlines: [
                                .image(dest: topURL, title: nil, alt: [.text(content: "Top Cell")], classification: .web),
                            ]),
                            MarkdownTableCellFfi(inlines: [.text(content: tallSpacer)]),
                            MarkdownTableCellFfi(inlines: [
                                .image(dest: bottomURL, title: nil, alt: [.text(content: "Bottom Cell")], classification: .web),
                            ]),
                        ],
                    ]
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let requestedURLs = Mutex<Set<String>>([])
        let pngData = NostrPublicEventTestFixtures.validPNGData
        let session = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { url in
                requestedURLs.withLock { $0.insert(url.absoluteString) }
                return pngData
            }
        )
        let state = AppState.test()
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            preparsedDocument: doc,
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        func findScrollView(in view: UIView) -> UIScrollView? {
            if let sv = view as? UIScrollView { return sv }
            for sub in view.subviews {
                if let found = findScrollView(in: sub) { return found }
            }
            return nil
        }

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Load images"), in: window) != nil
                    && findScrollView(in: window) != nil
            }
            let scrollView = try #require(findScrollView(in: window))
            let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            #expect(maxY > 200)

            // 1. Scroll to the bottom BEFORE granting consent and deterministically wait until the
            //    Bottom Cell placeholder actually enters the window's visible bounds and settles layout
            //    so SwiftUI delivers `.onScrollVisibilityChange(true)`.
            scrollView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            scrollView.layoutIfNeeded()
            try await eventually {
                window.layoutIfNeeded()
                guard let bottom = accessibilityElement(labeled: "Bottom Cell", in: window) else { return false }
                let frame = bottom.accessibilityFrame
                return !frame.isEmpty && window.bounds.intersects(frame)
            }
            for _ in 0..<3 {
                window.layoutIfNeeded()
                await Task.yield()
            }

            // 2. Scroll all the way back to the top BEFORE granting consent and deterministically wait
            //    until Bottom Cell leaves the window's visible bounds and Top Cell is visible again so
            //    SwiftUI delivers `.onScrollVisibilityChange(false)`.
            scrollView.setContentOffset(CGPoint(x: 0, y: -scrollView.adjustedContentInset.top), animated: false)
            scrollView.layoutIfNeeded()
            try await eventually {
                window.layoutIfNeeded()
                let topVisible: Bool = {
                    guard let top = accessibilityElement(labeled: "Top Cell", in: window) else { return false }
                    return !top.accessibilityFrame.isEmpty && window.bounds.intersects(top.accessibilityFrame)
                }()
                let bottomOffscreen: Bool = {
                    guard let bottom = accessibilityElement(labeled: "Bottom Cell", in: window) else { return true }
                    return bottom.accessibilityFrame.isEmpty || !window.bounds.intersects(bottom.accessibilityFrame)
                }()
                return topVisible && bottomOffscreen
            }
            for _ in 0..<3 {
                window.layoutIfNeeded()
                await Task.yield()
            }

            // 3. Grant consent while back at the top: wait until Top Cell finishes loading and layout
            //    plus any in-flight image tasks have settled, then verify Bottom Cell was NOT requested.
            try await press(L10n.string("Load images"), in: window)
            try await eventually {
                window.layoutIfNeeded()
                guard let top = accessibilityElement(labeled: "Top Cell", in: window) else { return false }
                return top.accessibilityHint == L10n.string("Opens fullscreen image")
            }
            await session.drainInFlightTasks()
            for _ in 0..<3 {
                window.layoutIfNeeded()
                await Task.yield()
            }
            #expect(requestedURLs.withLock { $0.contains(topURL) })
            #expect(!requestedURLs.withLock { $0.contains(bottomURL) })

            // 4. Scrolling back down (recomputing maxY after consent banner removal & Top Cell load)
            //    now brings Bottom Cell into the viewport and loads the bottom image.
            let updatedMaxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            scrollView.setContentOffset(CGPoint(x: 0, y: updatedMaxY), animated: false)
            scrollView.layoutIfNeeded()
            try await eventually {
                window.layoutIfNeeded()
                guard let bottom = accessibilityElement(labeled: "Bottom Cell", in: window) else { return false }
                return requestedURLs.withLock { $0.contains(bottomURL) }
                    && bottom.accessibilityHint == L10n.string("Opens fullscreen image")
            }
        }
    }

    @Test func previewCardCopyButtonCopiesRecoveredNeventInsteadOfCodeBlockNote() async throws {
        let note = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let nevent = try #require(
            NostrPublicEventReference.encodeNevent(
                eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex,
                authorPubkeyHex: NostrPublicEventTestFixtures.sampleAuthorHex,
                kind: 1,
                relays: ["wss://relay.copy.example.com"]
            )
        )
        let authoredNevent = "nostr:\(nevent.uppercased())"
        let plaintext = "```\nnostr:\(note)\n```\n\nCheck \(authoredNevent)"
        let doc = MarkdownDocumentFfi(
            blocks: [
                .codeBlock(kind: .fenced, info: "", content: "nostr:\(note)"),
                .paragraph(inlines: [
                    .text(content: "Check "),
                    .nostrUri(entity: MarkdownNostrEntityFfi(hrp: .nevent, bech32: nevent)),
                ]),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )
        let extracted = NostrPublicEventReference.extract(from: doc, plaintext: plaintext)
        let reference = try #require(extracted.first)
        let json = try NostrPublicEventTestFixtures.makeEventJSON(kind: 1, tags: [], content: "Copy nevent body")
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))

        let copied = Mutex<[String]>([])
        let state = AppState.test()
        let view = NostrEventPreviewCard(
            reference: reference,
            state: .loaded(card),
            isFromMe: false,
            authorDisplayName: { _ in "Alice" },
            onOpen: { _ in },
            onRetry: {},
            onCopyReference: { ref in copied.withLock { $0.append(ref) } }
        )
        .padding()

        try await withHostedWindow(NostrPublicEventTestFixtures.host(view, state: state)) { window in
            try await press(L10n.string("Copy reference"), in: window)
            #expect(copied.withLock { $0 } == [authoredNevent])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func copyReferenceCopiesVisibleLowercaseSpellingParsedByMarmotInsteadOfUppercaseFencedExample() async throws {
        let lowerNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let upperNote = lowerNote.uppercased()
        let messageText = """
        ```
        NOSTR:\(upperNote)
        ```

        Read nostr:\(lowerNote)
        """

        let extracted: [NostrPublicEventReference] = try await withTestClient { client in
            let parsedDoc = try await client.marmot.parseMarkdown(text: messageText)
            return NostrPublicEventReference.extract(from: parsedDoc, plaintext: messageText)
        }
        let reference = try #require(extracted.first)
        #expect(extracted.count == 1)
        #expect(reference.authoredReference == "nostr:\(lowerNote)")

        let json = try NostrPublicEventTestFixtures.makeEventJSON(kind: 1, tags: [], content: "Visible spelling body")
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let copied = Mutex<[String]>([])
        let state = AppState.test()
        let view = NostrEventPreviewCard(
            reference: reference,
            state: .loaded(card),
            isFromMe: false,
            authorDisplayName: { _ in "Alice" },
            onOpen: { _ in },
            onRetry: {},
            onCopyReference: { ref in copied.withLock { $0.append(ref) } }
        )
        .padding()

        try await withHostedWindow(NostrPublicEventTestFixtures.host(view, state: state)) { window in
            try await press(L10n.string("Copy reference"), in: window)
            #expect(copied.withLock { $0 } == ["nostr:\(lowerNote)"])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func copyReferenceCopiesVisibleLowercaseSpellingPastLinkTitleAndReferenceLinkDefinition() async throws {
        let lowerNote = try #require(
            NostrPublicEventReference.encodeNote(eventIdHex: NostrPublicEventTestFixtures.sampleEventIDHex)
        )
        let upperNote = lowerNote.uppercased()
        let linkTitleMessage = """
        [label](https://example.com "NOSTR:\(upperNote)")

        nostr:\(lowerNote)
        """
        let referenceLinkMessage = """
        [click][ref]

        nostr:\(lowerNote)

        [ref]: https://example.com/unique-dest

        ```
        NOSTR:\(upperNote)
        ```
        """

        let (linkTitleDoc, linkTitleRefs, refLinkDoc, refLinkRefs): (
            MarkdownDocumentFfi,
            [NostrPublicEventReference],
            MarkdownDocumentFfi,
            [NostrPublicEventReference]
        ) = try await withTestClient { client in
            let doc1 = try await client.marmot.parseMarkdown(text: linkTitleMessage)
            let refs1 = NostrPublicEventReference.extract(from: doc1, plaintext: linkTitleMessage)
            let doc2 = try await client.marmot.parseMarkdown(text: referenceLinkMessage)
            let refs2 = NostrPublicEventReference.extract(from: doc2, plaintext: referenceLinkMessage)
            return (doc1, refs1, doc2, refs2)
        }

        // Verify MDK actually emitted the visible token as a `.nostrUri` entity in both documents.
        func hasVisibleNostrUri(_ doc: MarkdownDocumentFfi) -> Bool {
            doc.blocks.contains { block in
                guard case .paragraph(let inlines) = block else { return false }
                return inlines.contains { inline in
                    if case .nostrUri(let entity) = inline { return entity.bech32 == lowerNote }
                    return false
                }
            }
        }
        #expect(hasVisibleNostrUri(linkTitleDoc))
        #expect(hasVisibleNostrUri(refLinkDoc))

        let linkTitleRef = try #require(linkTitleRefs.first)
        let refLinkRef = try #require(refLinkRefs.first)
        #expect(linkTitleRefs.count == 1)
        #expect(refLinkRefs.count == 1)
        #expect(linkTitleRef.authoredReference == "nostr:\(lowerNote)")
        #expect(refLinkRef.authoredReference == "nostr:\(lowerNote)")

        let json = try NostrPublicEventTestFixtures.makeEventJSON(kind: 1, tags: [], content: "Hosted copy attribution body")
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))

        for reference in [linkTitleRef, refLinkRef] {
            let copied = Mutex<[String]>([])
            let state = AppState.test()
            let view = NostrEventPreviewCard(
                reference: reference,
                state: .loaded(card),
                isFromMe: false,
                authorDisplayName: { _ in "Alice" },
                onOpen: { _ in },
                onRetry: {},
                onCopyReference: { ref in copied.withLock { $0.append(ref) } }
            )
            .padding()

            try await withHostedWindow(NostrPublicEventTestFixtures.host(view, state: state)) { window in
                try await press(L10n.string("Copy reference"), in: window)
                #expect(copied.withLock { $0 } == ["nostr:\(lowerNote)"])
            }
        }
    }

    @Test func groupModerationViewTapOpensNostrEventReader() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let articleTitle = "Moderated Article Headline"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", articleTitle]],
            content: "Reported Nostr article body."
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))

        let me = String(repeating: "11", count: 32)
        let other = String(repeating: "22", count: 32)
        let groupID = String(repeating: "ab", count: 16)
        let accountRef = "mod-nostr-\(UUID().uuidString)"
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: json, fetchedAt: 500) }
            },
            resolveRemote: { _, ref in
                PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
            }
        )
        let state = AppState.test(nostrPublicEventStore: store)
        state.accountStore.accounts = [
            AccountSummaryFfi(
                label: accountRef,
                accountIdHex: me,
                localSigning: true,
                signedOut: false,
                running: true
            ),
        ]
        state.activeAccountRef = accountRef

        let group = AppGroupRecordFfi(
            groupIdHex: groupID,
            endpoint: "",
            name: "Moderated Group",
            description: "",
            admins: [me],
            relays: [],
            nostrGroupIdHex: "",
            avatarUrl: nil,
            avatarDim: nil,
            avatarThumbhash: nil,
            encryptedMedia: AppGroupEncryptedMediaComponentFfi(
                componentId: 0,
                component: "",
                required: false,
                mediaFormat: "",
                allowedLocatorKinds: [],
                defaultBlobEndpoints: []
            ),
            archived: false,
            pendingConfirmation: false,
            selfMembership: .member,
            welcomerAccountIdHex: nil,
            viaWelcomeMessageIdHex: nil
        )
        let conversation = ConversationViewModel(appState: state, group: group)
        conversation.show()
        let reportedMessage = TimelineMessageRecordFfi(
            messageIdHex: String(repeating: "55", count: 32),
            sourceMessageIdHex: String(repeating: "55", count: 32),
            direction: "received",
            groupIdHex: groupID,
            sender: other,
            plaintext: "Check \(naddr)",
            contentTokens: MarkdownDocumentFfi(
                blocks: [.paragraph(inlines: [.text(content: "Check \(naddr)")])],
                truncated: false,
                blankLinesBefore: Data()
            ),
            kind: MessageSemantics.kindChat,
            tags: [],
            timelineAt: 1_700_000_000,
            receivedAt: 1_700_000_000,
            replyToMessageIdHex: nil,
            replyPreview: nil,
            mediaJson: nil,
            media: [],
            groupSystem: nil,
            reactions: TimelineReactionSummaryFfi(byEmoji: [], userReactions: []),
            edit: nil,
            deleted: false,
            deletedByMessageIdHex: nil,
            invalidationStatus: nil
        )

        actor ModerationNostrFixture: GroupModerationClient {
            let message: TimelineMessageRecordFfi
            init(message: TimelineMessageRecordFfi) { self.message = message }
            func contentReports(accountRef: String, groupID: String, after: String?) async throws -> ContentReportPageFfi {
                ContentReportPageFfi(
                    reports: [
                        ContentReportFfi(
                            reportIdHex: "report-nostr-1",
                            messageIdHex: message.messageIdHex,
                            messageAuthor: message.sender,
                            reporter: message.sender,
                            reason: .spam,
                            explanation: "Check link",
                            reportedAt: 1_700_000_010,
                            dismissed: false
                        ),
                    ],
                    nextCursor: nil
                )
            }
            func reportedMessage(accountRef: String, groupID: String, messageID: String) async throws -> TimelineMessageRecordFfi? {
                message
            }
            func dismissReport(accountRef: String, groupID: String, reportID: String) async throws -> SendSummaryFfi {
                SendSummaryFfi(published: 1, messageIds: [])
            }
            func deleteMessage(accountRef: String, groupIdHex: String, targetMessageId: String) async throws -> SendSummaryFfi {
                SendSummaryFfi(published: 1, messageIds: [])
            }
        }

        let moderationModel = GroupModerationModel(client: ModerationNostrFixture(message: reportedMessage))
        let view = NavigationStack {
            GroupModerationView(conversation: conversation, model: moderationModel)
        }
        let controller = NostrPublicEventTestFixtures.host(view, state: state)

        try await withHostedWindow(controller) { window in
            var cardButton: NSObject?
            try await eventually {
                window.layoutIfNeeded()
                cardButton = accessibilityElementContaining(articleTitle, in: window)
                return cardButton != nil
            }
            #expect(try #require(cardButton).accessibilityActivate())

            try await eventually {
                window.layoutIfNeeded()
                guard let presented = controller.presentedViewController?.view else { return false }
                return accessibilityElement(labeled: articleTitle, in: presented) != nil
                    && accessibilityElement(labeled: L10n.string("Close"), in: presented) != nil
            }
        }
        _ = reference
        _ = card
    }

    @Test func tallTableRowGatesOffscreenImageLoadsUntilScrolledIntoViewport() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let topURL = "https://cdn.example.com/table-top.png"
        let bottomURL = "https://cdn.example.com/table-bottom.png"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Tall Table"]],
            content: "Tall table"
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let tallSpacer = Array(repeating: "Long paragraph filler line to push the second table image well below the viewport.", count: 80)
            .joined(separator: "\n\n")
        let doc = MarkdownDocumentFfi(
            blocks: [
                .table(
                    alignments: [.none, .none, .none],
                    header: [
                        MarkdownTableCellFfi(inlines: [.text(content: "Top")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Spacer")]),
                        MarkdownTableCellFfi(inlines: [.text(content: "Bottom")]),
                    ],
                    rows: [
                        [
                            MarkdownTableCellFfi(inlines: [
                                .image(dest: topURL, title: nil, alt: [.text(content: "Top Table Image")], classification: .web),
                            ]),
                            MarkdownTableCellFfi(inlines: [.text(content: tallSpacer)]),
                            MarkdownTableCellFfi(inlines: [
                                .image(dest: bottomURL, title: nil, alt: [.text(content: "Bottom Table Image")], classification: .web),
                            ]),
                        ],
                    ]
                ),
            ],
            truncated: false,
            blankLinesBefore: Data()
        )

        let requestedURLs = Mutex<Set<String>>([])
        let pngData = NostrPublicEventTestFixtures.validPNGData
        let session = NostrReaderImageSession(
            accountScope: "account-a",
            cache: NostrReaderImageCache(),
            fetchImage: { url in
                requestedURLs.withLock { $0.insert(url.absoluteString) }
                return pngData
            }
        )
        let state = AppState.test()
        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            preparsedDocument: doc,
            imageSessionOverride: session,
            authorDisplayNameOverride: { _ in "Alice" }
        )

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
            try await press(L10n.string("Load images"), in: window)

            // Wait for the visible top image in the tall table row to load.
            try await eventually {
                requestedURLs.withLock { $0.contains(topURL) }
            }
            // The bottom image is far below the viewport and must not have been requested yet.
            #expect(!requestedURLs.withLock { $0.contains(bottomURL) })

            // Scroll the reader's UIScrollView to the bottom so the second table cell enters the viewport.
            func findScrollView(in view: UIView) -> UIScrollView? {
                if let sv = view as? UIScrollView { return sv }
                for sub in view.subviews {
                    if let found = findScrollView(in: sub) { return found }
                }
                return nil
            }
            let scrollView = try #require(findScrollView(in: window))
            let maxY = max(0, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
            scrollView.setContentOffset(CGPoint(x: 0, y: maxY), animated: false)
            scrollView.layoutIfNeeded()

            try await eventually {
                requestedURLs.withLock { $0.contains(bottomURL) }
            }
        }
    }

    @Test func readerShowsLoadingStateDuringInitialParseWithoutFlashingRawMarkdown() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let rawBody = "## Raw Markdown Heading\n\n![Hidden](https://cdn.example.com/hidden.png)"
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Async Parse Article"]],
            content: rawBody
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let parsedDoc = MarkdownDocumentFfi(
            blocks: [.paragraph(inlines: [.text(content: "Parsed reader content")])],
            truncated: false,
            blankLinesBefore: Data()
        )

        let parseEntered = TestLatch()
        let parseRelease = TestLatch()
        let state = AppState.test()

        let reader = NostrEventReaderView(
            reference: reference,
            card: card,
            accountScope: "account-a",
            parseMarkdownOverride: { _ in
                parseEntered.signal()
                try? await parseRelease.wait()
                return parsedDoc
            },
            authorDisplayNameOverride: { _ in "Alice" }
        )

        try await withHostedWindow(NostrPublicEventTestFixtures.host(reader, state: state)) { window in
            try await parseEntered.wait()

            // While initial Markdown parsing is pending, show the loading state and NEVER flash raw Markdown.
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: L10n.string("Loading Nostr post…"), in: window) != nil
            }
            #expect(accessibilityElement(labeled: rawBody, in: window) == nil)

            // Once parsing finishes, loading disappears and parsed content renders.
            parseRelease.signal()
            try await eventually {
                window.layoutIfNeeded()
                return accessibilityElement(labeled: "Parsed reader content", in: window) != nil
                    && accessibilityElement(labeled: L10n.string("Loading Nostr post…"), in: window) == nil
            }
        }
    }
}

@MainActor
private func accessibilityElementContaining(_ substring: String, in object: Any) -> NSObject? {
    asksForAccessibilityElements
    if let element = object as? NSObject,
       let label = element.accessibilityLabel,
       label.contains(substring) {
        return element
    }
    if let container = object as? NSObject, let children = container.accessibilityElements {
        for child in children {
            if let match = accessibilityElementContaining(substring, in: child) {
                return match
            }
        }
    }
    if let view = object as? UIView {
        for subview in view.subviews {
            if let match = accessibilityElementContaining(substring, in: subview) {
                return match
            }
        }
    }
    return nil
}

@MainActor
@Observable
private final class SwipeDismissSheetHost {
    var isPresented = true
}
