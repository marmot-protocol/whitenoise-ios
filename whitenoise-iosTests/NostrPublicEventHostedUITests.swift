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

    @Test func hoistedReaderSurvivesAttachmentPresentationRefreshOfTimelineRow() async throws {
        let naddr = try NostrPublicEventTestFixtures.makeSampleNaddr()
        let reference = try #require(NostrPublicEventReference.parse(naddr))
        let json = try NostrPublicEventTestFixtures.makeEventJSON(
            kind: 30_023,
            tags: [["d", NostrPublicEventTestFixtures.sampleSlug], ["title", "Hoisted Reader Article"]],
            content: "Readable body."
        )
        let card = NostrPublicEventCardModel.from(event: try #require(NostrPublicEvent.decode(from: json)))
        let doc = MarkdownDocumentFfi(
            blocks: [.paragraph(inlines: [.text(content: "Persistent reader paragraph")])],
            truncated: false,
            blankLinesBefore: Data()
        )
        let store = NostrPublicEventStore(
            readCached: { _, refs in
                refs.map { PublicEventPreviewFfi(reference: $0, state: .present, eventJson: json, fetchedAt: 500) }
            },
            resolveRemote: { _, ref in
                PublicEventPreviewFfi(reference: ref, state: .present, eventJson: json, fetchedAt: 500)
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

        struct ConversationHoistedSheetHarness: View {
            let reference: NostrPublicEventReference
            let store: NostrPublicEventStore
            let doc: MarkdownDocumentFfi
            @State private var presentedNostrEvent: NostrPresentedEvent?

            var body: some View {
                VStack {
                    NostrEventPreviewCardsSection(
                        references: [reference],
                        isFromMe: false,
                        storeOverride: store,
                        authorDisplayNameOverride: { _ in "Alice" },
                        onOpenEvent: { presentedNostrEvent = $0 }
                    )
                    // Mirrors ConversationView's timeline row identity replacement on attachment refreshes.
                    .id(AttachmentPresentationState.shared.revision)
                }
                .padding()
                .sheet(item: $presentedNostrEvent) { event in
                    NostrEventReaderView(
                        reference: event.reference,
                        card: event.card,
                        accountScope: event.accountScope,
                        preparsedDocument: doc,
                        authorDisplayNameOverride: { _ in "Alice" }
                    )
                }
            }
        }

        let controller = NostrPublicEventTestFixtures.host(
            ConversationHoistedSheetHarness(reference: reference, store: store, doc: doc),
            state: state
        )

        try await withHostedWindow(controller) { window in
            let cardLabel = "\(L10n.string("Nostr Article")), Hoisted Reader Article, Alice"
            try await press(cardLabel, in: window)

            try await eventually {
                guard let sheetView = window.rootViewController?.presentedViewController?.view else { return false }
                sheetView.layoutIfNeeded()
                return accessibilityElement(labeled: "Persistent reader paragraph", in: sheetView) != nil
            }

            // Trigger attachment presentation revision bumps that replace the underlying row view.
            AttachmentPresentationState.shared.invalidate()
            AttachmentPresentationState.shared.invalidate()
            await Task.yield()

            // Hoisted reader must remain presented with its content intact.
            let sheetView = try #require(window.rootViewController?.presentedViewController?.view)
            sheetView.layoutIfNeeded()
            #expect(accessibilityElement(labeled: "Persistent reader paragraph", in: sheetView) != nil)
            #expect(card.title == "Hoisted Reader Article")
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
@Observable
private final class SwipeDismissSheetHost {
    var isPresented = true
}
