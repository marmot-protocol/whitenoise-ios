import Foundation
import CryptoKit
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct TimelineProjectionBoundaryTests {
    @Test func readerUsesUpdatedSourceBytesWhileItsRowIsLoaded() throws {
        let model = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let id = hexId(1)
        var record = timelineRecord(messageIdHex: id, plaintext: "Café")
        model.applyTimelinePage(.init(messages: [record], hasMoreBefore: true, hasMoreAfter: false), placement: .window)
        let row = try #require(model.timeline.first)
        record.plaintext = "Cafe\u{301}"
        model.applyTimelinePage(.init(messages: [record], hasMoreBefore: true, hasMoreAfter: false), placement: .window)
        let reader = try #require(model.readerMessage(rowID: row.id, messageID: id))
        #expect(reader.record.plaintext.utf8.elementsEqual(record.plaintext.utf8))
        model.applyTimelinePage(.init(messages: [], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        #expect(model.readerMessage(rowID: row.id, messageID: id) == nil)
    }

    @Test func aQuoteStopsAtTheFirstRenderedLine() {
        #expect(ConversationReplyPreview.excerpt("\n  First line  \n\nNext paragraph") == "First line")
    }

    @Test func rejectedSiblingsKeepTheirSlotAndCannotBecomeDownloadable() {
        let reference = mediaReference(sourceEpoch: 42)
        let outcomes: [MediaAttachmentOutcomeFfi] = [
            .rejected(attachmentIndex: 0, rejection: MediaAttachmentRejectionFfi(kind: .unsupportedFormat, detail: "peer supplied detail")),
            .accepted(attachmentIndex: 1, reference: reference),
            .rejected(attachmentIndex: 2, rejection: MediaAttachmentRejectionFfi(kind: .malformedField, detail: "untrusted")),
        ]
        let items = MessageMediaAttachment.displayItems(fromOutcomes: outcomes, ownerId: "message-a")
        #expect(items.count == 3)
        #expect(items[0].reference == nil)
        #expect(items[0].rejectionMessage == L10n.string("Unsupported attachment"))
        #expect(items[1].reference == reference)
        #expect(items[1].id.hasSuffix(":1"))
        #expect(items[2].rejectionMessage == L10n.string("Attachment couldn’t be read"))
        let another = MessageMediaAttachment.displayItems(fromOutcomes: outcomes, ownerId: "message-b")
        #expect(Set(items.map(\.id)).isDisjoint(with: another.map(\.id)))
    }

    @Test func changingOnlyTheSourceReplacesTheCachedAttachmentTarget() throws {
        let cache = ConversationMediaProjectionCache()
        let record = appRecord(messageIdHex: hexId(1), plaintext: "", tags: [])
        let item = TimelineItem(id: "row", kind: .message(record: record, status: .received), timestamp: 0)
        let outcomes: [MediaAttachmentOutcomeFfi] = [.accepted(attachmentIndex: 0, reference: mediaReference(sourceEpoch: 42))]
        cache.setOutcomes(outcomes, forMessageId: record.messageIdHex, sourceMessageId: hexId(2))
        cache.update(for: item)
        let original = try #require(cache.items(for: item).first)
        let recording = ConversationSpeech.Recording(displayID: original.id, target: try #require(original.localTarget))

        cache.setOutcomes(outcomes, forMessageId: record.messageIdHex, sourceMessageId: hexId(3))
        #expect(cache.update(for: item))
        let updated = try #require(cache.items(for: item).first)
        #expect(updated.id == original.id)
        #expect(updated.localTarget?.sourceMessageIdHex == hexId(3))
        #expect(!recording.matches(updated))
    }

    @Test func mediaCacheTreatsPresentEmptyRowProjectionAsAuthoritative() {
        let cache = ConversationMediaProjectionCache()
        let reference = mediaReference(sourceEpoch: 42)
        let record = appRecord(
            messageIdHex: hexId(1),
            plaintext: "caption",
            tags: [MessageSemantics.imetaTag(for: reference)]
        )

        // No mirrored row projection yet: local/optimistic compatibility records
        // may still render from tags.
        #expect(cache.build(for: record, ownerId: "msg:\(record.messageIdHex)").count == 1)

        // Once Marmot's row projection has been mirrored, even an empty projection
        // is truth. Do not re-derive media from tags and reintroduce source-epoch
        // or drop-bad disagreement in Swift.
        cache.setReferences([], forMessageId: record.messageIdHex)
        #expect(cache.build(for: record, ownerId: "msg:\(record.messageIdHex)").isEmpty)
    }

    @Test func timelineDoesNotRenderTagMediaWhenRowProjectionIsEmpty() throws {
        let counter = ProjectionBuildCounter()
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup(),
            projectionBuilders: counter.builders
        )
        let reference = mediaReference(sourceEpoch: 7)
        let record = timelineRecord(
            messageIdHex: hexId(2),
            plaintext: "caption",
            tags: [MessageSemantics.imetaTag(for: reference)],
            media: []
        )

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [record], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )

        let item = try #require(viewModel.timeline.first)
        #expect(viewModel.mediaItems(for: item).isEmpty)
        #expect(counter.mediaBuilds == 0)
    }

    @Test func mirroredNilReplyTargetDoesNotFallBackToTags() throws {
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup()
        )
        let target = timelineRecord(messageIdHex: hexId(3), plaintext: "target body")
        let reply = timelineRecord(
            messageIdHex: hexId(4),
            plaintext: "reply body",
            tags: [
                MessageTagFfi(values: [MessageSemantics.eventRefTag, target.messageIdHex]),
                MessageTagFfi(values: [MessageSemantics.quoteRefTag, target.messageIdHex]),
            ],
            replyToMessageIdHex: nil,
            replyPreview: nil
        )

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [target, reply], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )

        let replyRecord = try #require(viewModel.record(for: reply.messageIdHex))
        if let preview = viewModel.replyPreview(for: replyRecord) {
            Issue.record("Expected mirrored nil reply target to suppress tag fallback, got \(preview)")
        }
    }

    @Test(arguments: [false, true])
    func searchCountsOnlyRowsWithAVisibleSender(inDirectChat: Bool) {
        let app = AppState.test()
        let me = accountSummary("Active", byte: "ab")
        app.accountStore.accounts = [me]
        app.activeAccountRef = me.label
        var group = testGroup()
        if inDirectChat { group.name = "" }
        let model = ConversationViewModel(appState: app, group: group, initialMemberCount: 2)
        let first = timelineRecord(messageIdHex: hexId(1), plaintext: "First message")
        app.seedDiscoveredProfile(profileMetadata(displayName: "Dan"), forAccountIdHex: first.sender)
        let grouped = timelineRecord(messageIdHex: hexId(2), plaintext: "Second message")
        var own = timelineRecord(messageIdHex: hexId(3), plaintext: "My reply")
        own.direction = "sent"
        var ownWithMatch = timelineRecord(messageIdHex: hexId(4), plaintext: "See you soon")
        ownWithMatch.direction = "sent"
        var otherDevice = timelineRecord(messageIdHex: hexId(5), plaintext: "From my laptop")
        otherDevice.sender = me.accountIdHex
        model.applyTimelinePage(.init(messages: [first, grouped, own, ownWithMatch, otherDevice], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        model.search.activate()
        model.search.query = "Dan"
        #expect(model.search.matches.map(\.messageIdHex) == (inDirectChat ? [] : [first.messageIdHex]))
        model.search.query = "you"
        #expect(model.search.matches.map(\.messageIdHex) == [ownWithMatch.messageIdHex])
        model.search.query = IdentityPresentation.text(accountIdHex: me.accountIdHex, knownName: nil)
        #expect(model.search.matches.isEmpty)
    }

    @Test func searchCanSelectTheAgentNameOnTheActivityThatStartsItsCluster() {
        let app = AppState.test()
        let model = ConversationViewModel(appState: app, group: testGroup())
        var activity = timelineRecord(messageIdHex: hexId(1), plaintext: #"{"status":"thinking","text":"Checking the route"}"#)
        activity.kind = MessageSemantics.kindAgentActivity
        app.seedDiscoveredProfile(profileMetadata(displayName: "Trail guide"), forAccountIdHex: activity.sender)
        let answer = timelineRecord(messageIdHex: hexId(2), plaintext: "Take the east path")
        model.applyTimelinePage(.init(messages: [activity, answer], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        model.search.activate()
        for query in ["Trail guide", "Checking"] {
            model.search.query = query
            #expect(model.search.matches.map(\.messageIdHex) == [activity.messageIdHex])
        }
    }

    @Test func searchAndSpeechUseTheInlineThreadBodyAndSkipAnUnrelatedKind1111Payload() throws {
        let model = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let parent = timelineRecord(messageIdHex: hexId(70), plaintext: "Meet for lunch")
        var thread = timelineRecord(messageIdHex: hexId(71), plaintext: "Near the station", tags: [.init(values: ["e", parent.messageIdHex])],
                                    replyToMessageIdHex: parent.messageIdHex)
        thread.kind = MessageSemantics.kindComment
        var unrelated = timelineRecord(messageIdHex: hexId(72), plaintext: "Near the station")
        unrelated.kind = MessageSemantics.kindComment
        model.applyTimelinePage(.init(messages: [parent, thread, unrelated], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        model.search.activate()
        model.search.query = "station"
        #expect(model.search.matches.map(\.messageIdHex) == [thread.messageIdHex])
        let reply = try #require(model.record(for: thread.messageIdHex))
        #expect(model.replyPreview(for: reply)?.text == parent.plaintext)
        #expect(MessageSpeechPresentation.textActions(for: reply, myAccountID: nil, standaloneEmoji: false, hasSpokenText: true) == [.read])
        let unsupported = try #require(model.record(for: unrelated.messageIdHex))
        #expect(MessageSpeechPresentation.textActions(for: unsupported, myAccountID: nil, standaloneEmoji: false, hasSpokenText: true).isEmpty)
    }

    @Test func searchMatchesTheDocumentFilenameButSkipsUnlabeledMediaTiles() {
        let model = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let image = mediaReference(sourceEpoch: 42)
        var document = image
        document.mediaType = "application/pdf"
        document.fileName = "itinerary.pdf"
        let photo = timelineRecord(messageIdHex: hexId(1), plaintext: "", media: [image])
        let file = timelineRecord(messageIdHex: hexId(2), plaintext: "", media: [document])
        model.applyTimelinePage(.init(messages: [photo, file], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        model.search.activate()
        for query in [image.fileName, L10n.string("Photo"), "File"] {
            model.search.query = query
            #expect(model.search.matches.isEmpty)
        }
        model.search.query = "itinerary"
        #expect(model.search.matches.map(\.messageIdHex) == [file.messageIdHex])
    }

    @Test func searchMatchesAStickerCaptionButSkipsTheStandaloneStickerLabel() {
        let model = ConversationViewModel(appState: AppState.test(), group: testGroup())
        var captioned = timelineRecord(messageIdHex: hexId(1), plaintext: "Meet at six")
        captioned.sticker = .init(packCoordinate: "pack", shortcode: "wave", plaintextSha256: "hash")
        var standalone = timelineRecord(messageIdHex: hexId(2), plaintext: "")
        standalone.sticker = captioned.sticker
        model.applyTimelinePage(.init(messages: [captioned, standalone], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        model.search.activate()
        model.search.query = "six"
        #expect(model.search.matches.map(\.messageIdHex) == [captioned.messageIdHex])
        model.search.query = MessagePreview.stickerLabel
        #expect(model.search.matches.isEmpty)
    }

    @Test func searchUsesTheVisibleGIFCreditAndLocationLabel() {
        let model = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let gif = timelineRecord(messageIdHex: hexId(1), plaintext: "https://media.giphy.com/media/abc/giphy.mp4\nvia GIPHY · Otter")
        let location = timelineRecord(messageIdHex: hexId(2), plaintext: SharedLocationText.value(latitude: 45, longitude: 20))
        model.applyTimelinePage(.init(messages: [gif, location], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        model.search.activate()
        model.search.query = "Otter"
        #expect(model.search.matches.map(\.messageIdHex) == [gif.messageIdHex])
        model.search.query = L10n.string("Location")
        #expect(model.search.matches.map(\.messageIdHex) == [location.messageIdHex])
        model.search.query = "giphy.mp4"
        #expect(model.search.matches.isEmpty)
    }

    @Test func replyWithAnUnloadedTargetShowsOnlyAGenericQuote() throws {
        let model = ConversationViewModel(appState: AppState.test(), group: testGroup())
        let reply = timelineRecord(messageIdHex: hexId(4), plaintext: "My reply", replyToMessageIdHex: hexId(3))
        model.applyTimelinePage(.init(messages: [reply], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        let record = try #require(model.record(for: reply.messageIdHex))
        let preview = try #require(model.replyPreview(for: record))
        #expect(preview.name == L10n.string("Message"))
        #expect(preview.text == L10n.string("Message unavailable"))
        #expect(preview.media == nil)
    }

    @Test func projectedReplyTargetCanUseLoadedTargetAsPreviewFallback() throws {
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup()
        )
        let target = timelineRecord(messageIdHex: hexId(5), plaintext: "target body")
        let reply = timelineRecord(
            messageIdHex: hexId(6),
            plaintext: "reply body",
            replyToMessageIdHex: target.messageIdHex,
            replyPreview: nil
        )

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [target, reply], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )

        let replyRecord = try #require(viewModel.record(for: reply.messageIdHex))
        let preview = try #require(viewModel.replyPreview(for: replyRecord))
        #expect(preview.text == "target body")
    }

    @Test func quotesOfAnUntitledPollMatchWithAndWithoutAProjectedPreview() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: testGroup())
        var poll = timelineRecord(messageIdHex: hexId(20), plaintext: "")
        poll.kind = MessageSemantics.kindPoll
        poll.poll = PollProjectionFfi(
            question: "", options: [.init(id: "1", label: "Yes", votes: 0), .init(id: "2", label: "No", votes: 0)],
            pollType: .singleChoice, participants: 0, localSelection: [], creator: poll.sender, endsAt: nil, open: true
        )
        let fromTarget = timelineRecord(
            messageIdHex: hexId(21), plaintext: "Reply", replyToMessageIdHex: poll.messageIdHex
        )
        let offscreenPollID = hexId(23)
        let fromProjection = timelineRecord(
            messageIdHex: hexId(22), plaintext: "Another reply", replyToMessageIdHex: offscreenPollID,
            replyPreview: TimelineReplyPreviewFfi(
                messageIdHex: offscreenPollID, sender: poll.sender, plaintext: "", kind: poll.kind,
                mediaJson: nil, media: [], deleted: false
            )
        )
        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [poll, fromTarget, fromProjection], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        for reply in [fromTarget, fromProjection] {
            let record = try #require(viewModel.record(for: reply.messageIdHex))
            let quote = try #require(viewModel.replyPreview(for: record))
            #expect(quote.isPoll)
            #expect(quote.text == L10n.string("Poll"))
        }
    }

    @Test func quotesOfAKnownMalformedPollHideItsRawQuestion() throws {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: testGroup())
        var poll = timelineRecord(messageIdHex: hexId(20), plaintext: "Raw question")
        poll.kind = MessageSemantics.kindPoll
        let fallback = timelineRecord(messageIdHex: hexId(21), plaintext: "Reply", replyToMessageIdHex: poll.messageIdHex)
        let projected = timelineRecord(messageIdHex: hexId(22), plaintext: "Another reply", replyToMessageIdHex: poll.messageIdHex,
            replyPreview: .init(messageIdHex: poll.messageIdHex, sender: poll.sender, plaintext: poll.plaintext,
                                kind: poll.kind, mediaJson: nil, media: [], deleted: false))
        viewModel.applyTimelinePage(.init(messages: [poll, fallback, projected], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        for reply in [fallback, projected] {
            let record = try #require(viewModel.record(for: reply.messageIdHex))
            #expect(viewModel.replyPreview(for: record)?.text == L10n.string("This poll can’t be displayed."))
        }
    }

    @Test func projectedReplyPreviewCarriesResolvedMediaWithoutAnotherLookup() throws {
        let counter = ProjectionBuildCounter()
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup(),
            projectionBuilders: counter.builders
        )
        let targetID = hexId(11)
        let reference = mediaReference(sourceEpoch: 23)
        let reply = timelineRecord(
            messageIdHex: hexId(12),
            plaintext: "reply body",
            replyToMessageIdHex: targetID,
            replyPreview: TimelineReplyPreviewFfi(
                messageIdHex: targetID,
                sender: hexId(10),
                plaintext: "",
                kind: MessageSemantics.kindChat,
                mediaJson: nil,
                media: [reference],
                deleted: false
            )
        )

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [reply], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )

        let replyRecord = try #require(viewModel.record(for: reply.messageIdHex))
        let preview = try #require(viewModel.replyPreview(for: replyRecord))
        #expect(preview.media?.reference == reference)
        #expect(preview.media?.id.contains(targetID) == true)
        #expect(counter.mediaBuilds == 0)

        var target = timelineRecord(messageIdHex: targetID, plaintext: "", media: [reference])
        target.sourceMessageIdHex = hexId(35)
        _ = viewModel.timelineStore.applyTimelineRecord(target, updateTimeline: true)
        #expect(viewModel.replyPreview(for: replyRecord)?.media?.localTarget?.sourceMessageIdHex == hexId(35))
    }

    @Test func markdownProjectionCacheSkipsUnchangedWindowRows() throws {
        let counter = ProjectionBuildCounter()
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup(),
            projectionBuilders: counter.builders
        )
        let tokens = doc([.paragraph(inlines: [.text(content: "hello **world**")])])
        let record = timelineRecord(
            messageIdHex: hexId(7),
            plaintext: "hello **world**",
            contentTokens: tokens
        )

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [record], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        #expect(counter.markdownBuilds == 1)

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [record], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        #expect(counter.markdownBuilds == 1)

        let updated = timelineRecord(
            messageIdHex: record.messageIdHex,
            plaintext: "hello again",
            contentTokens: doc([.paragraph(inlines: [.text(content: "hello again")])])
        )
        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [updated], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        #expect(counter.markdownBuilds == 2)
    }

    @Test func mediaProjectionCacheSkipsUnchangedWindowRows() throws {
        let counter = ProjectionBuildCounter()
        let viewModel = ConversationViewModel(
            appState: AppState.test(),
            group: testGroup(),
            projectionBuilders: counter.builders
        )
        let reference = mediaReference(sourceEpoch: 7)
        let record = timelineRecord(
            messageIdHex: hexId(8),
            plaintext: "caption",
            tags: [MessageSemantics.imetaTag(for: reference)],
            media: [reference]
        )

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [record], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        #expect(counter.mediaBuilds == 1)

        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [record], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        #expect(counter.mediaBuilds == 1)

        let updatedReference = mediaReference(sourceEpoch: 8)
        let updated = timelineRecord(
            messageIdHex: record.messageIdHex,
            plaintext: record.plaintext,
            tags: [MessageSemantics.imetaTag(for: updatedReference)],
            media: [updatedReference]
        )
        viewModel.applyTimelinePage(
            TimelinePageFfi(messages: [updated], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        #expect(counter.mediaBuilds == 2)
    }

    @Test func automaticReadWithoutASourceNeverUsesLegacyCacheOrDownloader() async throws {
        let reference = mediaReference(sourceEpoch: 7, plaintext: Data([1]))
        let media = MessageMediaAttachment(id: "unresolved", reference: reference,
            fileName: reference.fileName, mediaType: reference.mediaType, dim: nil, localData: nil)
        let cache = CountingConversationMediaCache()
        cache.cachedDataToReturn = Data([1])
        var downloads = 0
        let downloader = ConversationMediaDownloader(cache: cache, downloadMedia: { _, _, _, _, _ in
            downloads += 1
            throw AttachmentReadError.unavailable
        })
        await #expect(throws: AttachmentReadError.unavailable) {
            _ = try await downloader.data(for: media, groupIdHex: testGroupId, appState: nil)
        }
        #expect(downloads == 0)
        #expect(cache.cachedDataCalls == 0)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func mediaDownloaderProbesDecryptedCacheOnlyOnceBeforeDownload() async throws {
        let downloadedData = Data([0x09, 0x0a, 0x0b])
        let reference = mediaReference(sourceEpoch: 7, plaintext: downloadedData)
        var media = MessageMediaAttachment(
            id: "message-a:\(reference.plaintextSha256):0:0",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        media.ownerMessageIdHex = "message-a"
        let cached = CountingConversationMediaCache()
        let downloaded = DownloadMediaSpy(data: downloadedData)
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["93.184.216.34"] },
            downloadMedia: { client, accountRef, groupIdHex, messageIdHex, reference in
                try await downloaded.download(
                    client: client,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    messageIdHex: messageIdHex,
                    reference: reference
                )
            }
        )
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-a"

            let data = try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)

            #expect(data == downloaded.data)
            #expect(cached.cachedDataCalls == 1)
            #expect(cached.storedPayloads == [downloaded.data])
            #expect(cached.storedReferenceHashes == [reference.plaintextSha256])
            #expect(cached.storedSourceEpochs == [reference.sourceEpoch])
            #expect(downloaded.accountRefs == ["account-a"])
            #expect(downloaded.groupIds == [testGroupId])
            #expect(downloaded.messageIds == ["message-a"])
            #expect(downloaded.referenceHashes == [reference.plaintextSha256])
            #expect(downloaded.sourceEpochs == [reference.sourceEpoch])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func mediaDownloaderRejectsPlaintextHashMismatchBeforeCaching() async throws {
        let reference = mediaReference(sourceEpoch: 7, plaintext: Data([0x01]))
        var media = MessageMediaAttachment(
            id: "message-a:\(reference.plaintextSha256):0:0",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        media.ownerMessageIdHex = "message-a"
        let cached = CountingConversationMediaCache()
        let downloaded = DownloadMediaSpy(data: Data([0xff]))
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["93.184.216.34"] },
            downloadMedia: { client, accountRef, groupIdHex, messageIdHex, reference in
                try await downloaded.download(
                    client: client,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    messageIdHex: messageIdHex,
                    reference: reference
                )
            }
        )
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-a"

            await #expect(throws: ConversationMediaDownloader.MediaDataError.plaintextHashMismatch) {
                _ = try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)
            }
            #expect(cached.storedPayloads.isEmpty)
        }
    }

    @Test func mediaDownloaderRejectsUnsafeStaticLocatorBeforeCacheOrNativeDownload() async throws {
        let reference = mediaReference(
            sourceEpoch: 7,
            locatorValue: "http://media.example/a.png"
        )
        var media = MessageMediaAttachment(
            id: "message-a:\(reference.plaintextSha256):0:0",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        let cached = CountingConversationMediaCache()
        let downloaded = DownloadMediaSpy(data: Data([0x01]))
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["93.184.216.34"] },
            downloadMedia: { client, accountRef, groupIdHex, messageIdHex, reference in
                try await downloaded.download(
                    client: client,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    messageIdHex: messageIdHex,
                    reference: reference
                )
            }
        )
        let appState = AppState.test()
        appState.activeAccountRef = "account-a"

        await #expect(throws: ConversationMediaDownloader.MediaDataError.unsafeLocator) {
            _ = try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)
        }
        #expect(cached.cachedDataCalls == 0)
        #expect(downloaded.referenceHashes.isEmpty)
    }

    @Test func mediaDownloaderRejectsPrivateDnsBeforeNativeDownload() async throws {
        let reference = mediaReference(sourceEpoch: 7)
        var media = MessageMediaAttachment(
            id: "message-a:\(reference.plaintextSha256):0:0",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        let cached = CountingConversationMediaCache()
        let downloaded = DownloadMediaSpy(data: Data([0x01]))
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["10.0.0.5"] },
            downloadMedia: { client, accountRef, groupIdHex, messageIdHex, reference in
                try await downloaded.download(
                    client: client,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    messageIdHex: messageIdHex,
                    reference: reference
                )
            }
        )
        let appState = AppState.test()
        appState.activeAccountRef = "account-a"

        await #expect(throws: ConversationMediaDownloader.MediaDataError.unsafeLocator) {
            _ = try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)
        }
        #expect(cached.cachedDataCalls == 1)
        #expect(downloaded.referenceHashes.isEmpty)
    }

    @Test func mediaUploadIntegrityKeepsRewrittenReferencesWithoutMarkingThemCacheable() async {
        let unchangedData = Data([0x01, 0x02])
        let rewrittenData = Data([0x03, 0x04])
        let unchangedReference = mediaReference(sourceEpoch: 7, plaintext: unchangedData)
        let rewrittenReference = mediaReference(sourceEpoch: 8, plaintext: Data([0xff]))

        let verified = await MediaUploadIntegrity.verifiedAttachments(
            plaintexts: [unchangedData, rewrittenData],
            references: [unchangedReference, rewrittenReference]
        )

        #expect(verified.map(\.index) == [0, 1])
        #expect(verified.map(\.data) == [unchangedData, rewrittenData])
        #expect(verified.map(\.reference.plaintextSha256) == [
            unchangedReference.plaintextSha256,
            rewrittenReference.plaintextSha256,
        ])
        #expect(verified.map(\.matchesLocalPlaintext) == [true, false])
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func mediaDownloaderIgnoresHashMismatchedCacheHit() async throws {
        let downloadedData = Data([0x0c, 0x0d, 0x0e])
        let reference = mediaReference(sourceEpoch: 7, plaintext: downloadedData)
        var media = MessageMediaAttachment(
            id: "message-a:\(reference.plaintextSha256):0:0",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        media.ownerMessageIdHex = "message-a"
        let cached = CountingConversationMediaCache()
        cached.cachedDataToReturn = Data([0xff])
        let downloaded = DownloadMediaSpy(data: downloadedData)
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["93.184.216.34"] },
            downloadMedia: { client, accountRef, groupIdHex, messageIdHex, reference in
                try await downloaded.download(
                    client: client,
                    accountRef: accountRef,
                    groupIdHex: groupIdHex,
                    messageIdHex: messageIdHex,
                    reference: reference
                )
            }
        )
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-a"

            let data = try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)

            #expect(data == downloadedData)
            #expect(cached.cachedDataCalls == 1)
            #expect(cached.storedPayloads == [downloadedData])
            #expect(downloaded.referenceHashes == [reference.plaintextSha256])
        }
    }

    @Test(arguments: [false, true])
    func mediaDownloaderUsesTheInjectedCachesPurgeGeneration(purgeInjectedCache: Bool) async throws {
        let data = Data([0x01, 0x02])
        let reference = mediaReference(sourceEpoch: 7, plaintext: data)
        var media = MessageMediaAttachment(
            id: "cache-generation-test",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        let cached = CountingConversationMediaCache()
        cached.cachedDataToReturn = data
        cached.blocksCachedDataRead = true
        let downloader = ConversationMediaDownloader(cache: cached)
        let request = Task { try await downloader.data(for: media, groupIdHex: testGroupId, appState: nil) }
        try await cached.waitForCachedDataRead()

        if purgeInjectedCache {
            cached.producerGeneration += 1
        } else {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            #expect(MessageMediaCache.purgeAllDecryptedMedia(cachesDirectory: root))
        }
        cached.releaseCachedDataRead()

        if purgeInjectedCache {
            await #expect(throws: CancellationError.self) { try await request.value }
        } else {
            #expect(try await request.value == data)
        }
        #expect(cached.storedPayloads.isEmpty)
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func mediaDownloaderRejectsDownloadWhenCacheIsPurgedDuringStore() async throws {
        let data = Data([0x03, 0x04])
        let reference = mediaReference(sourceEpoch: 7, plaintext: data)
        var media = MessageMediaAttachment(
            id: "download-purge-test",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        media.ownerMessageIdHex = "download-purge-msg"
        let cached = CountingConversationMediaCache()
        cached.invalidatesDuringStore = true
        let downloaded = DownloadMediaSpy(data: data)
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["93.184.216.34"] },
            downloadMedia: downloaded.download
        )
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-a"

            await #expect(throws: CancellationError.self) {
                try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)
            }
            #expect(cached.storedPayloads.isEmpty)
            #expect(downloaded.messageIds == ["download-purge-msg"])
            #expect(downloaded.referenceHashes == [reference.plaintextSha256])
        }
    }

    @Test(.marmotRuntimeConcurrencyLimit)
    func mediaDownloaderFailsClosedWhenLegacyMessageIdIsMissing() async throws {
        let data = Data([0x05, 0x06])
        let reference = mediaReference(sourceEpoch: 7, plaintext: data)
        var media = MessageMediaAttachment(
            id: "orphan-attachment",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        let cached = CountingConversationMediaCache()
        let downloaded = DownloadMediaSpy(data: data)
        let downloader = ConversationMediaDownloader(
            cache: cached,
            locatorResolver: { _ in ["93.184.216.34"] },
            downloadMedia: downloaded.download
        )
        try await withTestClient { client in
            let appState = AppState.test(client: client)
            appState.activeAccountRef = "account-a"

            await #expect(throws: AttachmentReadError.unavailable) {
                _ = try await downloader.data(for: media, groupIdHex: testGroupId, appState: appState)
            }
            #expect(downloaded.messageIds.isEmpty)
        }
    }

    @Test func mediaDownloaderCoalescesConcurrentCacheVerification() async throws {
        let cachedData = Data(repeating: 0x5a, count: 512 * 1024)
        let reference = mediaReference(sourceEpoch: 7, plaintext: cachedData)
        var media = MessageMediaAttachment(
            id: "message-a:\(reference.plaintextSha256):0:0",
            reference: reference,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            dim: nil,
            localData: nil
        )
        media.demand = .explicit
        let cached = CountingConversationMediaCache()
        cached.cachedDataToReturn = cachedData
        cached.blocksCachedDataRead = true
        let downloader = ConversationMediaDownloader(cache: cached)

        let first = Task {
            try await downloader.data(for: media, groupIdHex: testGroupId, appState: nil)
        }
        try await cached.waitForCachedDataRead()
        let secondRequestStarted = TestLatch()
        let second = Task<Data, Error> {
            secondRequestStarted.signal()
            return try await downloader.data(for: media, groupIdHex: testGroupId, appState: nil)
        }
        try await secondRequestStarted.wait()
        cached.releaseCachedDataRead()

        let firstResult = try await first.value
        let secondResult = try await second.value
        #expect(firstResult == cachedData)
        #expect(secondResult == cachedData)
        #expect(cached.cachedDataCalls == 1)
        #expect(cached.storedPayloads.isEmpty)
    }

    private func timelineRecord(
        messageIdHex: String,
        plaintext: String,
        contentTokens: MarkdownDocumentFfi = MarkdownDocumentFfi.emptyDocument,
        tags: [MessageTagFfi] = [],
        media: [MediaAttachmentReferenceFfi] = [],
        replyToMessageIdHex: String? = nil,
        replyPreview: TimelineReplyPreviewFfi? = nil
    ) -> TimelineMessageRecordFfi {
        TimelineMessageRecordFfi(
            messageIdHex: messageIdHex,
            sourceMessageIdHex: nil,
            direction: "received",
            groupIdHex: testGroupId,
            sender: hexId(10),
            plaintext: plaintext,
            contentTokens: contentTokens,
            kind: MessageSemantics.kindChat,
            tags: tags,
            timelineAt: UInt64(Int(messageIdHex.suffix(2), radix: 16) ?? 1),
            receivedAt: UInt64(Int(messageIdHex.suffix(2), radix: 16) ?? 1),
            replyToMessageIdHex: replyToMessageIdHex,
            replyPreview: replyPreview,
            mediaJson: nil,
            media: media,
            groupSystem: nil,
            reactions: TimelineReactionSummaryFfi(byEmoji: [], userReactions: []),
            edit: nil,
            deleted: false,
            deletedByMessageIdHex: nil,
            invalidationStatus: nil
        )
    }

    private func doc(_ blocks: [MarkdownBlockFfi]) -> MarkdownDocumentFfi {
        MarkdownDocumentFfi(blocks: blocks, truncated: false)
    }

    private func appRecord(
        messageIdHex: String,
        plaintext: String,
        tags: [MessageTagFfi]
    ) -> AppMessageRecordFfi {
        AppMessageRecordFfi(
            messageIdHex: messageIdHex,
            direction: "sent",
            groupIdHex: testGroupId,
            sender: hexId(10),
            plaintext: plaintext,
            contentTokens: MarkdownDocumentFfi.emptyDocument,
            kind: MessageSemantics.kindChat,
            tags: tags,
            recordedAt: 1,
            receivedAt: 1
        )
    }

    private func mediaReference(
        sourceEpoch: UInt64,
        plaintext: Data? = nil,
        locatorValue: String = "https://media.example/4444444444444444444444444444444444444444444444444444444444444444.bin"
    ) -> MediaAttachmentReferenceFfi {
        MediaAttachmentReferenceFfi(
            locators: [MediaLocatorFfi(kind: "blossom-v1", value: locatorValue)],
            ciphertextSha256: hex32("44"),
            plaintextSha256: plaintext.map(sha256Hex(of:)) ?? hex32("33"),
            nonceHex: String(repeating: "22", count: 12),
            fileName: "a.png",
            mediaType: "image/png",
            version: .v1,
            sourceEpoch: sourceEpoch,
            dim: nil,
            thumbhash: nil
        )
    }

    private func sha256Hex(of data: Data) -> String {
        SHA256.hash(data: data)
            .map { String(format: "%02x", $0) }
            .joined()
    }

    private func testGroup() -> AppGroupRecordFfi {
        AppGroupRecordFfi(
            groupIdHex: testGroupId,
            endpoint: "",
            name: "Test Group",
            description: "",
            admins: [],
            relays: [],
            nostrGroupIdHex: "",
            avatarUrl: nil,
            avatarDim: nil,
            avatarThumbhash: nil,
            encryptedMedia: AppGroupEncryptedMediaComponentFfi(
                componentId: 0x8008,
                component: "marmot.group.encrypted-media.v1",
                required: true,
                mediaFormat: EncryptedMediaVersionFfi.v1.wireValue,
                allowedLocatorKinds: ["blossom-v1"],
                defaultBlobEndpoints: [
                    AppBlobEndpointFfi(locatorKind: "blossom-v1", baseUrl: "https://blossom.primal.net")
                ]
            ),
            archived: false,
            pendingConfirmation: false,
            welcomerAccountIdHex: nil,
            viaWelcomeMessageIdHex: nil
        )
    }
}

@MainActor
private final class CountingConversationMediaCache: ConversationMediaCacheAccessing {
    var producerGeneration = 0
    var invalidatesDuringStore = false
    private(set) var cachedDataCalls = 0
    private(set) var storedPayloads: [Data] = []
    private(set) var storedReferenceHashes: [String] = []
    private(set) var storedSourceEpochs: [UInt64] = []
    var cachedDataToReturn: Data?
    var blocksCachedDataRead = false
    private let cachedDataReadStarted = TestLatch()
    private let cachedDataReadReleased = TestLatch()

    func isCurrent(_ producerGeneration: Int) -> Bool { producerGeneration == self.producerGeneration }

    func cachedData(for reference: MediaAttachmentReferenceFfi) async -> Data? {
        cachedDataCalls += 1
        if blocksCachedDataRead {
            cachedDataReadStarted.signal()
            try? await cachedDataReadReleased.wait()
        }
        return cachedDataToReturn
    }

    func waitForCachedDataRead() async throws {
        try await cachedDataReadStarted.wait()
    }

    func releaseCachedDataRead() {
        cachedDataReadReleased.signal()
    }

    func store(_ data: Data, for reference: MediaAttachmentReferenceFfi, producerGeneration: Int?) async {
        if invalidatesDuringStore { self.producerGeneration += 1 }
        guard producerGeneration == self.producerGeneration else { return }
        storedPayloads.append(data)
        storedReferenceHashes.append(reference.plaintextSha256)
        storedSourceEpochs.append(reference.sourceEpoch)
    }
}

@MainActor
private final class DownloadMediaSpy {
    let data: Data
    private(set) var accountRefs: [String] = []
    private(set) var groupIds: [String] = []
    private(set) var messageIds: [String] = []
    private(set) var referenceHashes: [String] = []
    private(set) var sourceEpochs: [UInt64] = []

    init(data: Data) {
        self.data = data
    }

    func download(
        client: MarmotClient,
        accountRef: String,
        groupIdHex: String,
        messageIdHex: String,
        reference: MediaAttachmentReferenceFfi
    ) async throws -> MediaDownloadResultFfi {
        _ = client
        accountRefs.append(accountRef)
        groupIds.append(groupIdHex)
        messageIds.append(messageIdHex)
        referenceHashes.append(reference.plaintextSha256)
        sourceEpochs.append(reference.sourceEpoch)
        return MediaDownloadResultFfi(
            plaintext: data,
            fileName: reference.fileName,
            mediaType: reference.mediaType,
            sizeBytes: UInt64(data.count),
            verification: AttachmentVerificationFfi(
                kind: .unknown,
                declaredMediaType: reference.mediaType,
                declaredMatch: .unrecognized,
                openClass: .document,
                fileName: reference.fileName
            )
        )
    }
}

private let testGroupId = String(repeating: "b", count: 64)

private func hexId(_ n: Int) -> String {
    String(format: "%064x", n)
}

private func hex32(_ byte: String) -> String {
    String(repeating: byte, count: 32)
}
