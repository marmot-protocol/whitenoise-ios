import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct ConversationSearchModelTests {
    @Test func anActivityWithADocumentIsSearchableByItsDisplayedFilename() {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Chat"))
        let document = encryptedMediaReference(fileName: "route-plan.pdf", mediaType: "application/pdf", sourceEpoch: 1)
        let activity = timelineRecord(messageIdHex: hex("ac"), plaintext: #"{"status":"thinking","text":"Checking the map"}"#,
                                      kind: MessageSemantics.kindAgentActivity, timelineAt: 1, media: [document])
        viewModel.applyTimelinePage(.init(messages: [activity], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        viewModel.search.activate()
        viewModel.search.query = "route-plan"
        #expect(viewModel.search.currentMatch?.messageIdHex == activity.messageIdHex)
    }

    @Test func searchesAllAttachmentFilenamesAndCategoriesAndWebLinkDestinations() {
        let viewModel = ConversationViewModel(appState: AppState.test(), group: group(name: "Chat"))
        let photo = encryptedMediaReference(fileName: "sunset-beach.jpg", mediaType: "image/jpeg", sourceEpoch: 1)
        let video = encryptedMediaReference(fileName: "demo-reel.mp4", mediaType: "video/mp4", sourceEpoch: 1)
        let voice = encryptedMediaReference(fileName: "standup-note.m4a", mediaType: "audio/mp4", sourceEpoch: 1)
        let doc = encryptedMediaReference(fileName: "roadmap.pdf", mediaType: "application/pdf", sourceEpoch: 1)

        let photoMsg = timelineRecord(messageIdHex: hex("11"), plaintext: "", timelineAt: 1, media: [photo])
        let videoMsg = timelineRecord(messageIdHex: hex("12"), plaintext: "", timelineAt: 2, media: [video])
        let voiceMsg = timelineRecord(messageIdHex: hex("13"), plaintext: "", timelineAt: 3, media: [voice])
        let docMsg = timelineRecord(messageIdHex: hex("14"), plaintext: "", timelineAt: 4, media: [doc])
        let labeledLinkMsg = timelineRecord(
            messageIdHex: hex("15"),
            plaintext: "Read [Quarterly Plan](https://docs.example.org/q4-plan)",
            contentTokens: MarkdownDocumentFfi(
                blocks: [.paragraph(inlines: [
                    .text(content: "Read "),
                    .link(
                        dest: "https://docs.example.org/q4-plan",
                        title: nil,
                        children: [.text(content: "Quarterly Plan")],
                        classification: .web,
                        verdict: .external(url: "https://docs.example.org/q4-plan", displayHost: nil, confirmationReasons: [])
                    ),
                ])],
                truncated: false
            ),
            timelineAt: 5
        )
        let wwwLinkMsg = timelineRecord(
            messageIdHex: hex("16"),
            plaintext: "Visit www.marmot.example/spec",
            contentTokens: MarkdownDocumentFfi(
                blocks: [.paragraph(inlines: [
                    .text(content: "Visit "),
                    .autolink(
                        url: "www.marmot.example/spec",
                        kind: .www,
                        classification: .web,
                        verdict: .external(url: "https://www.marmot.example/spec", displayHost: nil, confirmationReasons: [])
                    ),
                ])],
                truncated: false
            ),
            timelineAt: 6
        )

        viewModel.applyTimelinePage(
            .init(messages: [photoMsg, videoMsg, voiceMsg, docMsg, labeledLinkMsg, wwwLinkMsg], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        viewModel.search.activate()

        viewModel.search.query = "sunset-beach"
        #expect(viewModel.search.currentMatch?.messageIdHex == photoMsg.messageIdHex)
        viewModel.search.query = "photo"
        #expect(viewModel.search.currentMatch?.messageIdHex == photoMsg.messageIdHex)

        viewModel.search.query = "demo-reel"
        #expect(viewModel.search.currentMatch?.messageIdHex == videoMsg.messageIdHex)
        viewModel.search.query = "video"
        #expect(viewModel.search.currentMatch?.messageIdHex == videoMsg.messageIdHex)

        viewModel.search.query = "standup-note"
        #expect(viewModel.search.currentMatch?.messageIdHex == voiceMsg.messageIdHex)
        viewModel.search.query = "voice"
        #expect(viewModel.search.currentMatch?.messageIdHex == voiceMsg.messageIdHex)

        viewModel.search.query = "document"
        #expect(viewModel.search.currentMatch?.messageIdHex == docMsg.messageIdHex)

        viewModel.search.query = "Quarterly Plan"
        #expect(viewModel.search.currentMatch?.messageIdHex == labeledLinkMsg.messageIdHex)
        viewModel.search.query = "docs.example.org/q4-plan"
        #expect(viewModel.search.currentMatch?.messageIdHex == labeledLinkMsg.messageIdHex)

        viewModel.search.query = "www.marmot.example/spec"
        #expect(viewModel.search.currentMatch?.messageIdHex == wwwLinkMsg.messageIdHex)
        viewModel.search.query = "https://www.marmot.example/spec"
        #expect(viewModel.search.currentMatch?.messageIdHex == wwwLinkMsg.messageIdHex)

        // Editing a message replaces its old link match with the new destination.
        let editedLinkMsg = timelineRecord(
            messageIdHex: hex("15"),
            plaintext: "Read [Updated Plan](https://docs.example.org/q1-next)",
            contentTokens: MarkdownDocumentFfi(
                blocks: [.paragraph(inlines: [
                    .text(content: "Read "),
                    .link(
                        dest: "https://docs.example.org/q1-next",
                        title: nil,
                        children: [.text(content: "Updated Plan")],
                        classification: .web,
                        verdict: .external(url: "https://docs.example.org/q1-next", displayHost: nil, confirmationReasons: [])
                    ),
                ])],
                truncated: false
            ),
            timelineAt: 5
        )
        viewModel.applyTimelinePage(
            .init(messages: [photoMsg, videoMsg, voiceMsg, docMsg, editedLinkMsg, wwwLinkMsg], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        viewModel.search.refreshAfterTimelineChange()
        viewModel.search.query = "q4-plan"
        #expect(viewModel.search.matches.isEmpty)
        viewModel.search.query = "q1-next"
        #expect(viewModel.search.currentMatch?.messageIdHex == editedLinkMsg.messageIdHex)

        // Deleting or expiring messages removes them from search matches.
        var deletedDoc = docMsg
        deletedDoc.deleted = true
        viewModel.applyTimelinePage(
            .init(messages: [videoMsg, voiceMsg, deletedDoc, editedLinkMsg, wwwLinkMsg], hasMoreBefore: false, hasMoreAfter: false),
            placement: .window
        )
        viewModel.search.refreshAfterTimelineChange()
        viewModel.search.query = "sunset-beach"
        #expect(viewModel.search.matches.isEmpty)
        viewModel.search.query = "roadmap.pdf"
        #expect(viewModel.search.matches.isEmpty)
    }

    @Test func confirmedGenericVCardKeepsItsSearchableNameWithDocumentDownloadsOff() async throws {
        let app = AppState.test()
        let viewModel = ConversationViewModel(appState: app, group: group(name: "Chat"))
        let reference = encryptedMediaReference(fileName: "person.vcf", mediaType: "application/octet-stream", sourceEpoch: 1)
        let card = Data("BEGIN:VCARD\r\nVERSION:3.0\r\nFN:Avery Stone\r\nN:Stone;Avery;;;\r\nEND:VCARD\r\n".utf8)
        let draft = MediaDraftAttachment(fileName: "person.vcf", mediaType: "text/vcard", data: card, dim: nil)
        viewModel.timelineStore.mediaProjections.retainOwnSend(draft.displayItem, plaintextSha256: reference.plaintextSha256)
        let record = timelineRecord(messageIdHex: hex("ac"), direction: "sent", timelineAt: 1, media: [reference])
        viewModel.applyTimelinePage(.init(messages: [record], hasMoreBefore: false, hasMoreAfter: false), placement: .window)
        let row = try #require(viewModel.timeline.first { $0.id == TimelineItem.messageRowId(forMessageIdHex: record.messageIdHex) })
        let contact = try #require(viewModel.mediaItems(for: row).first)
        viewModel.search.activate()
        viewModel.search.query = "Avery"
        #expect(viewModel.search.currentMatch == nil)
        #expect(contact.id != draft.displayItem.id)
        let loader = ConversationMediaLoader { _ in
            Issue.record("A locally available contact should not request an attachment")
            throw AttachmentReadError.unavailable
        }
        let metadata = await loader.prefetchDocument(contact, isVisible: true, allowed: false)
        let name = try #require(metadata?.contactName)
        viewModel.search.registerContactName(name, for: contact.id, in: record.messageIdHex)
        #expect(viewModel.search.currentMatch?.messageIdHex == record.messageIdHex)

        viewModel.timelineStore.applyConversationWindowPage(.init(messages: [], hasMoreBefore: false, hasMoreAfter: false))
        viewModel.search.refreshAfterTimelineChange()
        #expect(viewModel.search.displayedContactName(for: contact.id) == nil)
        #expect(viewModel.search.currentMatch == nil)
    }

    /// A fake loaded window: entries in timeline order plus an older backlog
    /// that pages in one slice per `loadOlderPage` call.
    @MainActor
    private final class TimelineStub {
        var loaded: [ConversationSearchEntry]
        var olderBacklog: [[ConversationSearchEntry]]
        private(set) var pagesServed = 0

        init(loaded: [ConversationSearchEntry], olderBacklog: [[ConversationSearchEntry]] = []) {
            self.loaded = loaded
            self.olderBacklog = olderBacklog
        }

        func attach(to model: ConversationSearchModel) {
            model.entriesProvider = { [weak self] in self?.loaded ?? [] }
            model.hasMoreBefore = { [weak self] in !(self?.olderBacklog.isEmpty ?? true) }
            model.loadOlderPage = { [weak self] in
                guard let self, !self.olderBacklog.isEmpty else { return }
                self.pagesServed += 1
                self.loaded = self.olderBacklog.removeLast() + self.loaded
            }
        }
    }

    private static func entry(_ id: String, _ text: String) -> ConversationSearchEntry {
        ConversationSearchEntry(itemId: "msg:\(id)", messageIdHex: id, text: text)
    }

    @Test func queryChangeIndexesMatchesAndTargetsNewestMatch() {
        let stub = TimelineStub(loaded: [
            Self.entry("a", "meet at noon"),
            Self.entry("b", "unrelated"),
            Self.entry("c", "team meeting")
        ])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()

        model.query = "meet"

        #expect(model.matches.map(\.messageIdHex) == ["a", "c"])
        #expect(model.currentMatch?.messageIdHex == "c")
        #expect(model.displayPosition == 1)
        #expect(model.scrollRequest?.itemId == "msg:c")
    }

    @Test func pollDeadlineScrollsOnlyWhenTheSelectedSearchResultChanges() {
        let stub = TimelineStub(loaded: [Self.entry("a", "Select one"), Self.entry("b", "Select one")])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "Select one"
        let originalRequest = model.scrollRequest

        model.refreshAfterSearchableContentChange()
        #expect(model.scrollRequest == originalRequest)
        stub.loaded[1] = Self.entry("b", "Final results")
        model.refreshAfterSearchableContentChange()
        #expect(model.scrollRequest?.itemId == "msg:a")
        #expect(model.matchingItemIDs == ["msg:a"])
    }

    @Test func aNewPageCanAddASearchMatchWithoutTakingTheViewport() {
        let stub = TimelineStub(loaded: [Self.entry("a", "Hello")])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "receipt"
        stub.loaded.insert(Self.entry("older", "receipt"), at: 0)
        model.refreshAfterSearchableContentChange { $0 == "a" }
        #expect(model.currentMatch?.itemId == "msg:older")
        #expect(model.scrollRequest == nil)
    }

    @Test func newSenderMatchScrollsWhileAnOlderQueryFinishesPaging() async {
        let stub = TimelineStub(loaded: [Self.entry("a", "Hello")], olderBacklog: [[]])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "first query"
        model.loadOlderPage = { [weak model] in
            guard let model else { return }
            model.query = "Alice"
            stub.loaded[0].labels = ["Alice"]
            model.refreshAfterSearchableContentChange()
        }
        await model.searchOlder()
        #expect(model.currentMatch?.itemId == "msg:a")
        #expect(model.scrollRequest?.itemId == "msg:a")
    }

    @Test func olderNavigationMovesThroughLoadedMatchesThenWraps() async {
        let stub = TimelineStub(loaded: [
            Self.entry("a", "meet at noon"),
            Self.entry("b", "team meeting")
        ])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"
        #expect(model.currentMatch?.messageIdHex == "b")

        await model.goToOlderMatch()
        #expect(model.currentMatch?.messageIdHex == "a")
        #expect(model.displayPosition == 2)

        // No older history, so stepping past the oldest match wraps to newest.
        await model.goToOlderMatch()
        #expect(model.currentMatch?.messageIdHex == "b")
        #expect(model.displayPosition == 1)
    }

    @Test func newerNavigationWrapsFromNewestToOldest() {
        let stub = TimelineStub(loaded: [
            Self.entry("a", "meet at noon"),
            Self.entry("b", "team meeting")
        ])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"
        #expect(model.currentMatch?.messageIdHex == "b")

        model.goToNewerMatch()
        #expect(model.currentMatch?.messageIdHex == "a")

        model.goToNewerMatch()
        #expect(model.currentMatch?.messageIdHex == "b")
    }

    @Test func olderNavigationPagesHistoryInUntilAMatchAppears() async {
        let stub = TimelineStub(
            loaded: [Self.entry("z", "meet me later")],
            olderBacklog: [
                [Self.entry("a", "old meeting notes")],
                [Self.entry("b", "nothing relevant")]
            ]
        )
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"
        #expect(model.currentMatch?.messageIdHex == "z")

        await model.goToOlderMatch()

        // Page 1 ("b") had no hit, page 2 ("a") did, both within the budget.
        #expect(stub.pagesServed == 2)
        #expect(model.currentMatch?.messageIdHex == "a")
        #expect(model.matches.map(\.messageIdHex) == ["a", "z"])
        #expect(model.scrollRequest?.itemId == "msg:a")
    }

    @Test func olderNavigationStopsAtThePagingBudget() async {
        let backlog = (0..<10).map { [Self.entry("old-\($0)", "nothing relevant")] }
        let stub = TimelineStub(
            loaded: [Self.entry("z", "meet me later")],
            olderBacklog: backlog
        )
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"

        await model.goToOlderMatch()

        #expect(stub.pagesServed == ConversationSearchPagingPolicy.maxOlderPagesPerStep)
        // Cursor stays on the loaded match, the continuation stays offered.
        #expect(model.currentMatch?.messageIdHex == "z")
        #expect(model.showsOlderContinuation)
    }

    @Test func searchOlderContinuationRunsAnotherBudgetedStep() async {
        let backlog = (0..<4).map { [Self.entry("old-\($0)", "nothing relevant")] }
        let stub = TimelineStub(
            loaded: [Self.entry("z", "meet me later")],
            olderBacklog: backlog
        )
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"

        await model.searchOlder()
        #expect(stub.pagesServed == ConversationSearchPagingPolicy.maxOlderPagesPerStep)

        await model.searchOlder()
        #expect(stub.pagesServed == 4)
        #expect(!model.showsOlderContinuation)
    }

    @Test func olderNavigationWrapsWhenPagedHistoryIsExhaustedWithoutAHit() async {
        let stub = TimelineStub(
            loaded: [
                Self.entry("a", "meet at noon"),
                Self.entry("b", "team meeting")
            ],
            olderBacklog: [[Self.entry("old", "nothing relevant")]]
        )
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"
        await model.goToOlderMatch()
        #expect(model.currentMatch?.messageIdHex == "a")

        // The one older page has no hit, so the step exhausts history and wraps.
        await model.goToOlderMatch()

        #expect(stub.pagesServed == 1)
        #expect(model.currentMatch?.messageIdHex == "b")
    }

    @Test func timelineChangeRefreshKeepsTheCursorOnTheSameRow() {
        let stub = TimelineStub(loaded: [
            Self.entry("a", "meet at noon"),
            Self.entry("b", "team meeting")
        ])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"
        model.goToNewerMatch()
        #expect(model.currentMatch?.messageIdHex == "a")

        stub.loaded.append(Self.entry("c", "another meetup"))
        model.refreshAfterTimelineChange()

        #expect(model.matches.map(\.messageIdHex) == ["a", "b", "c"])
        #expect(model.currentMatch?.messageIdHex == "a")
        #expect(model.displayPosition == 3)
    }

    @Test func endClearsAllSearchState() {
        let stub = TimelineStub(loaded: [Self.entry("a", "meet at noon")])
        let model = ConversationSearchModel()
        stub.attach(to: model)
        model.activate()
        model.query = "meet"
        #expect(!model.matches.isEmpty)

        model.end()

        #expect(!model.isActive)
        #expect(model.query.isEmpty)
        #expect(model.matches.isEmpty)
        #expect(model.currentIndex == nil)
        #expect(model.scrollRequest == nil)
        #expect(!model.isPagingOlder)
    }

    @Test func queryEditsWhileInactiveDoNotIndexMatches() {
        let stub = TimelineStub(loaded: [Self.entry("a", "meet at noon")])
        let model = ConversationSearchModel()
        stub.attach(to: model)

        model.query = "meet"

        #expect(model.matches.isEmpty)
        #expect(model.scrollRequest == nil)
    }
}
