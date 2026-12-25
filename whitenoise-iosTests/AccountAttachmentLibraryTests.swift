import Foundation
import Synchronization
import Testing
@testable import whitenoise_ios
@testable import MarmotKit

@MainActor
struct AccountAttachmentLibraryTests {
    @Test func mapsSharedEntriesAcrossChatsAndKeepsIdenticalFilesDistinct() {
        let emoji = makeEntry(
            groupID: "group-a",
            messageID: "msg-emoji",
            slot: 0,
            fileName: "smile.png",
            mediaType: "image/png",
            category: .image,
            role: .inlineEmoji,
            timestamp: 300
        )
        let first = makeEntry(
            groupID: "group-a",
            messageID: "msg-1",
            slot: 1,
            fileName: "report.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 200,
            metadataLimited: false
        )
        let second = makeEntry(
            groupID: "group-b",
            messageID: "msg-1",
            slot: 1,
            fileName: "report.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 100,
            metadataLimited: true
        )

        let items = AccountAttachmentLibraryPresentation.items(from: [emoji, first, second])

        #expect(items.count == 2)
        #expect(items.map(\.id) == ["group-a:msg-1:1", "group-b:msg-1:1"])
        #expect(Set(items.map(\.attachment.id)).count == 2)
        #expect(items.map(\.groupIdHex) == ["group-a", "group-b"])
        #expect(items.map(\.metadataLimited) == [false, true])
        #expect(items.first?.attachment.localTarget == AttachmentLocalTargetFfi(
            messageIdHex: "msg-1",
            sourceMessageIdHex: "src-msg-1",
            attachmentIndex: 1
        ))
    }

    @Test func filtersByCategoryAndFilenameSearch() {
        let photo = makeEntry(
            groupID: "group-a",
            messageID: "m1",
            slot: 0,
            fileName: "vacation.jpg",
            mediaType: "image/jpeg",
            category: .image,
            timestamp: 300
        )
        let doc = makeEntry(
            groupID: "group-b",
            messageID: "m2",
            slot: 0,
            fileName: "Invoice-2026.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 200
        )
        let audio = makeEntry(
            groupID: "group-a",
            messageID: "m3",
            slot: 0,
            fileName: "note.m4a",
            mediaType: "audio/mp4",
            category: .audio,
            timestamp: 100
        )
        let items = AccountAttachmentLibraryPresentation.items(from: [photo, doc, audio])

        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .all, searchText: "").count == 3)
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .media, searchText: "").map(\.messageIdHex) == ["m1"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .files, searchText: "").map(\.messageIdHex) == ["m2"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .audio, searchText: "").map(\.messageIdHex) == ["m3"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .all, searchText: "invoice").map(\.messageIdHex) == ["m2"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .media, searchText: "invoice").isEmpty)
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .all, searchText: "photo").map(\.messageIdHex) == ["m1"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .all, searchText: "document").map(\.messageIdHex) == ["m2"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .all, searchText: "voice message").map(\.messageIdHex) == ["m3"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .all, searchText: "audio").map(\.messageIdHex) == ["m3"])
        // Scoping by allowedGroupIds enforces active vs archived/unread/left chat scope boundaries.
        #expect(AccountAttachmentLibraryPresentation.filteredItems(
            items,
            category: .all,
            searchText: "invoice",
            allowedGroupIds: ["group-a"]
        ).isEmpty)
        #expect(AccountAttachmentLibraryPresentation.filteredItems(
            items,
            category: .all,
            searchText: "invoice",
            allowedGroupIds: ["group-b"]
        ).map(\.messageIdHex) == ["m2"])
    }

    @Test func allowedGroupIdsScopesModelSearchAndResetDiscardsStalePages() async {
        let activeEntry = makeEntry(
            groupID: "active-chat",
            messageID: "m-active",
            slot: 0,
            fileName: "budget.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 200
        )
        let archivedEntry = makeEntry(
            groupID: "archived-chat",
            messageID: "m-archived",
            slot: 0,
            fileName: "budget-old.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 100
        )
        let recorder = PageRecorder(responses: [
            .page(entries: [activeEntry, archivedEntry], version: version(1), nextCursor: nil, nextExpiry: nil),
        ])
        let model = AccountAttachmentLibraryModel()
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)
        model.searchText = "budget"
        model.allowedGroupIds = ["active-chat"]

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(model.filteredItems.map(\.messageIdHex) == ["m-active"])

        model.allowedGroupIds = ["archived-chat"]
        #expect(model.filteredItems.map(\.messageIdHex) == ["m-archived"])

        model.reset()
        #expect(model.items.isEmpty)
        #expect(model.filteredItems.isEmpty)
        #expect(model.scope == nil)
        #expect(model.searchText.isEmpty)
        #expect(model.allowedGroupIds == nil)
        #expect(model.selectedGroupIdHex == nil)
        #expect(!model.didLoad)

        // Reset clears filterOwnerAccount so a subsequent search under account B preserves its searchText.
        let accountBEntry = makeEntry(
            groupID: "b-chat",
            messageID: "m-b-1",
            slot: 0,
            fileName: "contract.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 300
        )
        let accountBUnmatched = makeEntry(
            groupID: "b-chat",
            messageID: "m-b-2",
            slot: 0,
            fileName: "unrelated.png",
            mediaType: "image/png",
            category: .image,
            timestamp: 250
        )
        let recorderB = PageRecorder(responses: [
            .page(entries: [accountBEntry, accountBUnmatched], version: version(1), nextCursor: nil, nextExpiry: nil),
        ])
        let scopeB = AccountAttachmentScope(account: "acc-2", accountID: "id-2", runtimeGeneration: 2)
        model.searchText = "contract"
        model.allowedGroupIds = ["b-chat"]
        await model.load(scope: scopeB, ownerScope: scopeB, hasActiveAccount: true, clientProvider: { recorderB.client })
        #expect(model.searchText == "contract")
        #expect(model.filteredItems.map(\.messageIdHex) == ["m-b-1"])

        // Rejected slots remain visible unfiltered, but never match category/filename queries.
        let rejectedEntry = AccountAttachmentEntryFfi(
            metadataLimited: false,
            groupIdHex: "b-chat",
            entry: AttachmentEntryFfi(
                messageIdHex: "m-rejected",
                sourceMessageIdHex: "src-m-rejected",
                sender: String(repeating: "aa", count: 32),
                timelineAt: 100,
                receivedAt: 100,
                sourceEpoch: 1,
                category: .file,
                role: .shared,
                attachment: .rejected(
                    attachmentIndex: 0,
                    rejection: MediaAttachmentRejectionFfi(kind: .unsupportedFormat, detail: "bad")
                )
            )
        )
        let rejectedItems = AccountAttachmentLibraryPresentation.items(from: [rejectedEntry])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(rejectedItems, category: .all, searchText: "").count == 1)
        for query in ["document", "file", "attachment"] {
            #expect(AccountAttachmentLibraryPresentation.filteredItems(rejectedItems, category: .all, searchText: query).isEmpty)
        }
    }

    @Test func updatingSearchTextWhileFirstPageIsInFlightFiltersAndContinuesWithoutStranding() async throws {
        let page0 = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "apple.png", mediaType: "image/png", category: .image, timestamp: 300)]
        let page1 = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "annual-report.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]
        let entered = TestLatch()
        let release = TestLatch()
        let recorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
                .page(entries: page1, version: version(1), nextCursor: nil, nextExpiry: nil),
            ],
            pauseFirstPage: (entered, release)
        )
        let model = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 2)
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)
        model.searchText = "a"
        model.allowedGroupIds = ["g1"]

        let loadTask = Task { @MainActor in
            await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        }
        try await entered.wait()
        // User refines query while page 1 is still in flight; load continues against live searchText.
        model.searchText = "annual"
        release.signal()
        await loadTask.value

        #expect(recorder.pageReadCount == 2)
        #expect(model.filteredItems.map(\.messageIdHex) == ["m2"])
    }

    @Test func incomingAdditionsPreserveLoadedPagesAndValidCursorUntilExplicitRefresh() async {
        let page0 = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "invoice-jan.pdf", mediaType: "application/pdf", category: .file, timestamp: 300)]
        let page1 = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "invoice-feb.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]
        let page2 = [makeEntry(groupID: "g1", messageID: "m3", slot: 0, fileName: "invoice-mar.pdf", mediaType: "application/pdf", category: .file, timestamp: 100)]
        let refreshed = [makeEntry(groupID: "g1", messageID: "m-new", slot: 0, fileName: "invoice-apr.pdf", mediaType: "application/pdf", category: .file, timestamp: 400)]

        let recorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
                .page(entries: page1, version: version(1), nextCursor: cursor("c2"), nextExpiry: nil),
                .page(entries: page2, version: version(1), nextCursor: nil, nextExpiry: nil),
                .page(entries: refreshed, version: version(2), nextCursor: nil, nextExpiry: nil),
            ],
            versionReads: [version(2)],
            versionComparator: { current, previous in
                current == previous ? .unchanged : .additions
            }
        )
        let model = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 0)
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)
        model.searchText = "invoice"
        model.allowedGroupIds = ["g1"]

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)
        #expect(model.items.map(\.messageIdHex) == ["m1", "m2"])
        #expect(model.hasMore)

        // Incoming addition marks Refresh available without discarding pages 1-2 or invalidating cursor "c2".
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(model.hasNewAttachments)
        #expect(model.items.map(\.messageIdHex) == ["m1", "m2"])
        #expect(model.hasMore)
        #expect(recorder.pageReadCount == 2)

        // Continuing pagination still uses cursor "c2" cleanly.
        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)
        #expect(model.items.map(\.messageIdHex) == ["m1", "m2", "m3"])
        #expect(recorder.recordedCursors.last == "c2")

        // Explicit Refresh (force: true) reloads from the newest page and clears hasNewAttachments.
        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, force: true)
        #expect(!model.hasNewAttachments)
        #expect(model.items.map(\.messageIdHex) == ["m-new"])
    }

    @Test func refreshNotificationDuringActivePageLoadIsRetainedAndCheckedAfterLoadSettles() async throws {
        let page0 = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "older.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]
        let reloaded = [makeEntry(groupID: "g1", messageID: "m-fresh", slot: 0, fileName: "fresh.pdf", mediaType: "application/pdf", category: .file, timestamp: 300)]

        // 1. Addition arriving mid-load is retained and surfaces hasNewAttachments after load settles without discarding pages.
        let enteredAdd = TestLatch()
        let releaseAdd = TestLatch()
        let addRecorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
            ],
            versionReads: [version(2)],
            versionComparator: { current, previous in
                current == previous ? .unchanged : .additions
            },
            pauseFirstPage: (enteredAdd, releaseAdd)
        )
        let addModel = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 0)
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)

        let addLoad = Task { @MainActor in
            await addModel.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { addRecorder.client })
        }
        try await enteredAdd.wait()
        await addModel.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { addRecorder.client })
        releaseAdd.signal()
        await addLoad.value

        #expect(addModel.items.map(\.messageIdHex) == ["m1"])
        #expect(addModel.hasMore)
        #expect(addModel.hasNewAttachments)
        #expect(addRecorder.pageReadCount == 1)

        // 2. Deletion/retention invalidation arriving mid-load triggers a restart reload once the active page finishes.
        let enteredRestart = TestLatch()
        let releaseRestart = TestLatch()
        let restartRecorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: nil, nextExpiry: nil),
                .page(entries: reloaded, version: version(2), nextCursor: nil, nextExpiry: nil),
            ],
            versionReads: [version(2)],
            versionComparator: { current, previous in
                current == previous ? .unchanged : .restartRequired
            },
            pauseFirstPage: (enteredRestart, releaseRestart)
        )
        let restartModel = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 0)
        let restartLoad = Task { @MainActor in
            await restartModel.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { restartRecorder.client })
        }
        try await enteredRestart.wait()
        await restartModel.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { restartRecorder.client })
        releaseRestart.signal()
        await restartLoad.value

        #expect(restartRecorder.pageReadCount == 2)
        #expect(restartModel.items.map(\.messageIdHex) == ["m-fresh"])
        #expect(!restartModel.hasNewAttachments)
    }

    @Test func deferredVersionRefreshDoesNotClobberConcurrentNextPageLoad() async throws {
        let page0 = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "one.pdf", mediaType: "application/pdf", category: .file, timestamp: 300)]
        let page1 = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "two.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]

        let page1Entered = TestLatch()
        let page1Release = TestLatch()
        let versionEntered = TestLatch()
        let versionRelease = TestLatch()
        let page2Entered = TestLatch()
        let page2Release = TestLatch()

        let recorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
                .page(entries: page1, version: version(1), nextCursor: nil, nextExpiry: nil),
            ],
            versionReads: [version(2)],
            versionComparator: { current, previous in
                current == previous ? .unchanged : .additions
            },
            pagePauses: [
                1: (page1Entered, page1Release),
                2: (page2Entered, page2Release),
            ],
            pauseVersionRead: (versionEntered, versionRelease)
        )
        let model = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 0)
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)

        // 1. Start page 1, queue a version refresh mid-load, then release page 1 into its deferred refreshVersion.
        let page1Task = Task { @MainActor in
            await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        }
        try await page1Entered.wait()
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        page1Release.signal()
        try await versionEntered.wait()

        // 2. While older deferred refreshVersion is suspended, user taps Load more (reusing the same generation).
        let page2Task = Task { @MainActor in
            await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)
        }
        try await page2Entered.wait()

        // 3. Complete the older deferred refreshVersion so page1Task's defer runs while page2Task is still in flight.
        versionRelease.signal()
        await page1Task.value
        #expect(model.isLoading)
        #expect(model.hasNewAttachments)

        // 4. Release page 2; its query-ownership guard must remain valid and deliver page 2 cleanly.
        page2Release.signal()
        await page2Task.value

        #expect(!model.isLoading)
        #expect(model.loadError == nil)
        #expect(model.items.map(\.messageIdHex) == ["m1", "m2"])
        #expect(model.hasNewAttachments)
    }

    @Test func queuedVersionRefreshSurvivesFailedPagedLoadAndRunsAfterRetry() async throws {
        let page0 = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "one.pdf", mediaType: "application/pdf", category: .file, timestamp: 300)]
        let page1 = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "two.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]

        let page2Entered = TestLatch()
        let page2Release = TestLatch()
        let recorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
                .invalidQuery,
                .page(entries: page1, version: version(1), nextCursor: nil, nextExpiry: nil),
            ],
            versionReads: [version(2)],
            versionComparator: { current, previous in
                current == previous ? .unchanged : .additions
            },
            pagePauses: [2: (page2Entered, page2Release)]
        )
        let model = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 0)
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(model.items.map(\.messageIdHex) == ["m1"])

        // Queue a version refresh during a page-2 continuation that subsequently fails.
        let failedPage2 = Task { @MainActor in
            await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)
        }
        try await page2Entered.wait()
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        page2Release.signal()
        await failedPage2.value
        #expect(model.loadError != nil)
        #expect(!model.hasNewAttachments)

        // Retrying page 2 succeeds from cursor "c1" and drains the retained version refresh.
        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)
        #expect(model.loadError == nil)
        #expect(model.items.map(\.messageIdHex) == ["m1", "m2"])
        #expect(model.hasNewAttachments)

        // Also verify cancellation when readPage returns normally (ignoring cancellation):
        // cursor must not advance and queued refresh must survive until the next load completes.
        let cancelEntered = TestLatch()
        let cancelRelease = TestLatch()
        let cancelRecorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
                .page(entries: page1, version: version(1), nextCursor: cursor("c2"), nextExpiry: nil),
                .page(entries: page1, version: version(1), nextCursor: nil, nextExpiry: nil),
            ],
            versionReads: [version(2)],
            versionComparator: { current, previous in
                current == previous ? .unchanged : .additions
            },
            pagePauses: [2: (cancelEntered, cancelRelease)],
            ignorePauseCancellation: true
        )
        let cancelModel = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 0)
        await cancelModel.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { cancelRecorder.client })
        #expect(cancelModel.items.map(\.messageIdHex) == ["m1"])

        let cancelledPage2 = Task { @MainActor in
            await cancelModel.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { cancelRecorder.client }, nextPage: true)
        }
        try await cancelEntered.wait()
        await cancelModel.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { cancelRecorder.client })
        cancelledPage2.cancel()
        cancelRelease.signal()
        await cancelledPage2.value

        #expect(cancelModel.items.map(\.messageIdHex) == ["m1"])
        #expect(!cancelModel.hasNewAttachments)

        // Subsequent Load more still resumes from cursor "c1" and drains the retained version refresh.
        await cancelModel.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { cancelRecorder.client }, nextPage: true)
        #expect(cancelRecorder.recordedCursors.last == "c1")
        #expect(cancelModel.items.map(\.messageIdHex) == ["m1", "m2"])
        #expect(cancelModel.hasNewAttachments)
    }

    @Test func rapidQueryChangesFilterSynchronouslyAndCancellationOrSuspensionClearsInFlightState() async throws {
        let page0 = [
            makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "alpha.pdf", mediaType: "application/pdf", category: .file, timestamp: 300),
            makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "beta.pdf", mediaType: "application/pdf", category: .file, timestamp: 200),
        ]
        let page1 = [
            makeEntry(groupID: "g1", messageID: "m3", slot: 0, fileName: "gamma.pdf", mediaType: "application/pdf", category: .file, timestamp: 100),
        ]
        let entered = TestLatch()
        let release = TestLatch()
        let recorder = PageRecorder(
            responses: [
                .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
                .page(entries: page1, version: version(1), nextCursor: nil, nextExpiry: nil),
            ],
            pausePageNumber: 2,
            pauseLatches: (entered, release)
        )
        let model = AccountAttachmentLibraryModel(pageLimit: 2, maxFilteredPageHops: 0)
        let scopeA = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)
        model.allowedGroupIds = ["g1"]

        await model.load(scope: scopeA, ownerScope: scopeA, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(recorder.pageReadCount == 1)

        // Rapid query changes after initial load re-filter in memory with zero additional page reads.
        for query in ["a", "al", "alp", "b", "beta", "zzz", "alpha"] {
            model.searchText = query
        }
        #expect(recorder.pageReadCount == 1)
        #expect(model.filteredItems.map(\.messageIdHex) == ["m1"])

        // Runtime suspension mid-continuation clears isLoading & inFlightQuery while preserving loaded pages.
        let nextPageTask = Task { @MainActor in
            await model.load(scope: scopeA, ownerScope: scopeA, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)
        }
        try await entered.wait()
        await model.load(scope: nil, ownerScope: scopeA, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(!model.isLoading)
        #expect(model.items.map(\.messageIdHex) == ["m1", "m2"])
        nextPageTask.cancel()
        release.signal()
        await nextPageTask.value
        #expect(!model.isLoading)
        #expect(model.loadError == nil)

        // Direct account switch clears previous account's searchText and allowedGroupIds.
        let scopeB = AccountAttachmentScope(account: "acc-2", accountID: "id-2", runtimeGeneration: 2)
        let recorderB = PageRecorder(responses: [
            .page(entries: [], version: version(1), nextCursor: nil, nextExpiry: nil),
        ])
        await model.load(scope: scopeB, ownerScope: scopeB, hasActiveAccount: true, clientProvider: { recorderB.client })
        #expect(model.searchText.isEmpty)
        #expect(model.allowedGroupIds == nil)
        #expect(model.items.isEmpty)
    }

    @Test func receivedRestrictedImageFormatsClassifyAsFilesRatherThanVisualMedia() {
        let jpeg = makeEntry(
            groupID: "group-a",
            messageID: "m-jpeg",
            slot: 0,
            fileName: "ok.jpg",
            mediaType: "image/jpeg",
            category: .image,
            timestamp: 400
        )
        let heic = makeEntry(
            groupID: "group-a",
            messageID: "m-heic",
            slot: 0,
            fileName: "IMG_0001.HEIC",
            mediaType: "image/heic",
            category: .image,
            timestamp: 300
        )
        let heif = makeEntry(
            groupID: "group-a",
            messageID: "m-heif",
            slot: 0,
            fileName: "photo.heif",
            mediaType: "image/heif",
            category: .image,
            timestamp: 200
        )
        let avif = makeEntry(
            groupID: "group-a",
            messageID: "m-avif",
            slot: 0,
            fileName: "photo.avif",
            mediaType: "image/avif",
            category: .image,
            timestamp: 100
        )
        let items = AccountAttachmentLibraryPresentation.items(from: [jpeg, heic, heif, avif])
        for item in items where item.messageIdHex != "m-jpeg" {
            #expect(!item.isVisual)
            #expect(item.isFile)
            #expect(item.category == .files)
            #expect(!item.groupSharedMediaItem.isVisual)
        }
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .media, searchText: "").map(\.messageIdHex) == ["m-jpeg"])
        #expect(AccountAttachmentLibraryPresentation.filteredItems(items, category: .files, searchText: "").map(\.messageIdHex) == ["m-heic", "m-heif", "m-avif"])
    }

    @Test func paginatesAcrossMultiplePagesAndRespectsBoundedFilteredHops() async {
        let page0 = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "a.jpg", mediaType: "image/jpeg", category: .image, timestamp: 300)]
        let page1 = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "b.jpg", mediaType: "image/jpeg", category: .image, timestamp: 200)]
        let page2 = [makeEntry(groupID: "g2", messageID: "m3", slot: 0, fileName: "c.jpg", mediaType: "image/jpeg", category: .image, timestamp: 100)]
        let page3 = [makeEntry(groupID: "g2", messageID: "m4", slot: 0, fileName: "spec.pdf", mediaType: "application/pdf", category: .file, timestamp: 50)]

        let recorder = PageRecorder(responses: [
            .page(entries: page0, version: version(1), nextCursor: cursor("c1"), nextExpiry: nil),
            .page(entries: page1, version: version(1), nextCursor: cursor("c2"), nextExpiry: nil),
            .page(entries: page2, version: version(1), nextCursor: cursor("c3"), nextExpiry: nil),
            .page(entries: page3, version: version(1), nextCursor: nil, nextExpiry: nil),
        ])
        let model = AccountAttachmentLibraryModel(pageLimit: 1, maxFilteredPageHops: 1)
        model.category = .files
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })

        // Stopped after initial page + 1 bounded hop (2 reads), leaving more history available.
        #expect(recorder.pageReadCount == 2)
        #expect(model.items.count == 2)
        #expect(model.filteredItems.isEmpty)
        #expect(model.hasMore)

        // Explicit Load more continues from cursor "c2" and reaches page 3's PDF.
        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)

        #expect(recorder.pageReadCount == 4)
        #expect(recorder.recordedCursors == [nil, "c1", "c2", "c3"])
        #expect(model.filteredItems.map(\.attachment.fileName) == ["spec.pdf"])
        #expect(!model.hasMore)
    }

    @Test func handlesVersionAdditionsRestartRequiredAndExpiryInvalidation() async {
        let initial = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "first.pdf", mediaType: "application/pdf", category: .file, timestamp: 100)]
        let reloaded = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "after-delete.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]
        let afterExpiry = [makeEntry(groupID: "g1", messageID: "m3", slot: 0, fileName: "after-expiry.pdf", mediaType: "application/pdf", category: .file, timestamp: 300)]

        let recorder = PageRecorder(
            responses: [
                .page(entries: initial, version: version(1), nextCursor: nil, nextExpiry: 500),
                .page(entries: reloaded, version: version(2), nextCursor: nil, nextExpiry: 600),
                .page(entries: afterExpiry, version: version(3), nextCursor: nil, nextExpiry: nil),
            ],
            versionReads: [version(1), version(10), version(20)],
            versionComparator: { current, previous in
                if current == previous { return .unchanged }
                if current == 10 { return .additions }
                return .restartRequired
            }
        )
        let model = AccountAttachmentLibraryModel()
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(model.items.map(\.messageIdHex) == ["m1"])
        #expect(!model.hasNewAttachments)

        // Unchanged version
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nowSeconds: 400)
        #expect(!model.hasNewAttachments)
        #expect(recorder.pageReadCount == 1)

        // Additions set banner without discarding loaded pages
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nowSeconds: 410)
        #expect(model.hasNewAttachments)
        #expect(model.items.map(\.messageIdHex) == ["m1"])
        #expect(recorder.pageReadCount == 1)

        // Restart required discards pages and reloads from head
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nowSeconds: 420)
        #expect(!model.hasNewAttachments)
        #expect(model.items.map(\.messageIdHex) == ["m2"])
        #expect(recorder.pageReadCount == 2)

        // Reaching nextExpiry (600) forces reload even without polling version
        await model.refreshVersion(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nowSeconds: 600)
        #expect(model.items.map(\.messageIdHex) == ["m3"])
        #expect(recorder.pageReadCount == 3)
    }

    @Test func recoversFromCursorMismatchByRestartingFromHeadOnce() async {
        let initial = [makeEntry(groupID: "g1", messageID: "m1", slot: 0, fileName: "a.pdf", mediaType: "application/pdf", category: .file, timestamp: 100)]
        let fresh = [makeEntry(groupID: "g1", messageID: "m2", slot: 0, fileName: "b.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)]

        let recorder = PageRecorder(responses: [
            .page(entries: initial, version: version(1), nextCursor: cursor("stale-cursor"), nextExpiry: nil),
            .cursorMismatch,
            .page(entries: fresh, version: version(2), nextCursor: nil, nextExpiry: nil),
        ])
        let model = AccountAttachmentLibraryModel()
        let scope = AccountAttachmentScope(account: "acc-1", accountID: "id-1", runtimeGeneration: 1)

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(model.items.map(\.messageIdHex) == ["m1"])

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client }, nextPage: true)

        #expect(recorder.recordedCursors == [nil, "stale-cursor", nil])
        #expect(model.items.map(\.messageIdHex) == ["m2"])
        #expect(model.loadError == nil)
    }

    @Test func discardsStaleAccountResultsAndResetsFiltersAcrossAccountSwitch() async throws {
        let gate = TestLatch()
        let entered = TestLatch()
        let accountAEntry = makeEntry(groupID: "group-a", messageID: "m-a", slot: 0, fileName: "secret-a.pdf", mediaType: "application/pdf", category: .file, timestamp: 100)
        let accountBEntry = makeEntry(groupID: "group-b", messageID: "m-b", slot: 0, fileName: "public-b.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)

        let recorder = PageRecorder(
            responses: [
                .page(entries: [accountAEntry], version: version(1), nextCursor: nil, nextExpiry: nil),
                .page(entries: [accountBEntry], version: version(1), nextCursor: nil, nextExpiry: nil),
            ],
            pauseFirstPage: (entered: entered, release: gate)
        )
        let model = AccountAttachmentLibraryModel()
        let scopeA = AccountAttachmentScope(account: "acc-a", accountID: "id-a", runtimeGeneration: 1)
        let scopeB = AccountAttachmentScope(account: "acc-b", accountID: "id-b", runtimeGeneration: 2)

        model.searchText = "secret"
        let firstTask = Task {
            await model.selectGroupFilter(
                "group-a",
                scope: scopeA,
                ownerScope: scopeA,
                hasActiveAccount: true,
                clientProvider: { recorder.client }
            )
        }
        try await entered.wait()

        // Switch to account B while account A's query is still in flight.
        await model.load(scope: scopeB, ownerScope: scopeB, hasActiveAccount: true, clientProvider: { recorder.client })
        gate.signal()
        await firstTask.value

        #expect(model.scope == scopeB)
        #expect(model.selectedGroupIdHex == nil)
        #expect(model.searchText.isEmpty)
        #expect(model.items.map(\.groupIdHex) == ["group-b"])
        #expect(model.itemByAttachmentID.values.allSatisfy { $0.groupIdHex == "group-b" })
        #expect(recorder.recordedQueries.last?.groups.isEmpty == true)
    }

    @Test func sameAccountRuntimeRestartPreservesFiltersWhileReloading() async {
        let first = makeEntry(groupID: "group-a", messageID: "m1", slot: 0, fileName: "invoice.pdf", mediaType: "application/pdf", category: .file, timestamp: 100)
        let second = makeEntry(groupID: "group-a", messageID: "m2", slot: 0, fileName: "invoice-2.pdf", mediaType: "application/pdf", category: .file, timestamp: 200)

        let recorder = PageRecorder(responses: [
            .page(entries: [first], version: version(1), nextCursor: nil, nextExpiry: nil),
            .page(entries: [second], version: version(2), nextCursor: nil, nextExpiry: nil),
        ])
        let model = AccountAttachmentLibraryModel()
        let gen1 = AccountAttachmentScope(account: "acc-a", accountID: "id-a", runtimeGeneration: 1)
        let gen2 = AccountAttachmentScope(account: "acc-a", accountID: "id-a", runtimeGeneration: 2)

        model.searchText = "invoice"
        await model.selectGroupFilter(
            "group-a",
            scope: gen1,
            ownerScope: gen1,
            hasActiveAccount: true,
            clientProvider: { recorder.client }
        )
        #expect(model.items.map(\.messageIdHex) == ["m1"])

        // Background suspend (nil scope, active account still signed in) then resume on gen2.
        await model.load(scope: nil, ownerScope: nil, hasActiveAccount: true, clientProvider: { recorder.client })
        await model.load(scope: gen2, ownerScope: gen2, hasActiveAccount: true, clientProvider: { recorder.client })

        #expect(model.selectedGroupIdHex == "group-a")
        #expect(model.searchText == "invoice")
        #expect(recorder.recordedQueries.last?.groups == ["group-a"])
        #expect(model.items.map(\.messageIdHex) == ["m2"])
    }

    @Test func filterChangeDuringSameOwnerReadPauseInvalidatesPagesAndReloadsOnResume() async {
        let groupAItem = makeEntry(
            groupID: "group-a",
            messageID: "m1",
            slot: 0,
            fileName: "alpha.pdf",
            mediaType: "application/pdf",
            category: .file,
            timestamp: 100
        )
        let groupBItem = makeEntry(
            groupID: "group-b",
            messageID: "m2",
            slot: 0,
            fileName: "beta.mp4",
            mediaType: "video/mp4",
            category: .video,
            timestamp: 200,
            metadataLimited: true
        )

        let recorder = PageRecorder(responses: [
            .page(entries: [groupAItem], version: version(1), nextCursor: nil, nextExpiry: nil),
            .page(entries: [groupBItem], version: version(2), nextCursor: nil, nextExpiry: nil),
        ])
        let model = AccountAttachmentLibraryModel()
        let scope = AccountAttachmentScope(account: "acc-a", accountID: "id-a", runtimeGeneration: 1)

        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(model.items.map(\.groupIdHex) == ["group-a"])

        // Runtime reads become temporarily unavailable (same owner scope, readable == nil)
        // while the user changes the chat filter to group-b.
        await model.selectGroupFilter(
            "group-b",
            scope: nil,
            ownerScope: scope,
            hasActiveAccount: true,
            clientProvider: { recorder.client }
        )
        #expect(model.selectedGroupIdHex == "group-b")
        #expect(model.items.isEmpty)

        // When reads resume with a normal load (force: false), the new filter must be fetched.
        await model.load(scope: scope, ownerScope: scope, hasActiveAccount: true, clientProvider: { recorder.client })
        #expect(recorder.recordedQueries.count == 2)
        #expect(recorder.recordedQueries.last?.groups == ["group-b"])
        #expect(model.items.map(\.groupIdHex) == ["group-b"])
        let loaded = model.items.first
        #expect(loaded != nil)
        #expect(loaded.flatMap { model.itemByAttachmentID[$0.attachment.id]?.metadataLimited } == true)
    }

    @Test func galleryFilterExcludesOtherMetadataLimitedItemsAndAutomaticReadHonorsBoundsAndLockdownMode() throws {
        let visual = AccountAttachmentLibraryPresentation.items(from: [
            makeEntry(
                groupID: "group-a", messageID: "m1", slot: 0, fileName: "ok.jpg",
                mediaType: "image/jpeg", category: .image, timestamp: 300, metadataLimited: false
            ),
            makeEntry(
                groupID: "group-invite", messageID: "m2", slot: 0, fileName: "invite1.jpg",
                mediaType: "image/jpeg", category: .image, timestamp: 200, metadataLimited: true
            ),
            makeEntry(
                groupID: "group-invite", messageID: "m3", slot: 0, fileName: "invite2.jpg",
                mediaType: "image/jpeg", category: .image, timestamp: 100, metadataLimited: true
            ),
        ])
        try #require(visual.count == 3)
        let accepted = visual[0]
        let inviteOne = visual[1]

        // Opening an accepted photo excludes all metadata-limited invite photos from carousel swipes.
        #expect(
            AccountAttachmentLibraryPresentation.galleryItems(
                from: visual,
                openingAttachmentID: accepted.attachment.id
            ).map(\.id) == [accepted.id]
        )
        // Explicitly tapping an invite photo still opens that photo, without including other invite photos.
        #expect(
            AccountAttachmentLibraryPresentation.galleryItems(
                from: visual,
                openingAttachmentID: inviteOne.attachment.id
            ).map(\.id) == [accepted.id, inviteOne.id]
        )

        #expect(accepted.groupSharedMediaItem.senderAccountIdHex == accepted.senderPubkeyHex)
        #expect(AccountAttachmentLibraryPresentation.allowsAutomaticRead(
            for: accepted, allowsAutomaticMediaLoads: true, allowsAttachmentScope: true
        ))
        #expect(!AccountAttachmentLibraryPresentation.allowsAutomaticRead(
            for: accepted, allowsAutomaticMediaLoads: true, allowsAttachmentScope: false
        ))
        #expect(!AccountAttachmentLibraryPresentation.allowsAutomaticRead(
            for: accepted, allowsAutomaticMediaLoads: false, allowsAttachmentScope: true
        ))
        #expect(!AccountAttachmentLibraryPresentation.allowsAutomaticRead(
            for: inviteOne, allowsAutomaticMediaLoads: true, allowsAttachmentScope: true
        ))

        var automaticImage = accepted.attachment
        automaticImage.demand = .automatic
        automaticImage.previewByteLimit = nil
        #expect(
            AccountAttachmentLibraryPresentation.boundedRequest(for: automaticImage).previewByteLimit
                == MediaDraftProcessor.maxImageSourceBytes
        )
        var explicitImage = accepted.attachment
        explicitImage.demand = .explicit
        explicitImage.previewByteLimit = nil
        #expect(AccountAttachmentLibraryPresentation.boundedRequest(for: explicitImage).previewByteLimit == nil)
    }
}

// MARK: - Fixtures

private func version(_ value: Int) -> AccountAttachmentHistoryClient.VersionBox {
    AccountAttachmentHistoryClient.VersionBox(raw: value)
}

private func cursor(_ value: String) -> AccountAttachmentHistoryClient.CursorBox {
    AccountAttachmentHistoryClient.CursorBox(raw: value)
}

private func makeEntry(
    groupID: String,
    messageID: String,
    slot: UInt32,
    fileName: String,
    mediaType: String,
    category: AttachmentCategoryFfi,
    role: AttachmentRoleFfi = .shared,
    timestamp: UInt64,
    metadataLimited: Bool = false
) -> AccountAttachmentEntryFfi {
    let hashSeed = String("\(groupID):\(messageID):\(slot)".utf8.reduce(0) { $0 &+ UInt64($1) }, radix: 16)
    let hash = String(repeating: "0", count: max(0, 64 - hashSeed.count)) + hashSeed
    let reference = MediaAttachmentReferenceFfi(
        locators: [MediaLocatorFfi(kind: "blossom-v1", value: "https://example.com/media/\(messageID)")],
        ciphertextSha256: String(repeating: "1", count: 64),
        plaintextSha256: hash,
        nonceHex: String(repeating: "2", count: 24),
        fileName: fileName,
        mediaType: mediaType,
        version: .v1,
        sourceEpoch: 1,
        dim: nil,
        thumbhash: nil
    )
    let entry = AttachmentEntryFfi(
        messageIdHex: messageID,
        sourceMessageIdHex: "src-\(messageID)",
        sender: String(repeating: "aa", count: 32),
        timelineAt: timestamp,
        receivedAt: timestamp,
        sourceEpoch: 1,
        category: category,
        role: role,
        attachment: .accepted(attachmentIndex: slot, reference: reference)
    )
    return AccountAttachmentEntryFfi(
        metadataLimited: metadataLimited,
        groupIdHex: groupID,
        entry: entry
    )
}

private final class PageRecorder: Sendable {
    private struct State: Sendable {
        var responses: [AccountAttachmentHistoryClient.PageRead]
        var versionReads: [AccountAttachmentHistoryClient.VersionBox]
        var pausedPages: Set<Int> = []
        var didPauseVersionRead = false
        var pageReadCount = 0
        var recordedCursors: [String?] = []
        var recordedQueries: [AccountAttachmentQueryFfi] = []
    }

    private let state: Mutex<State>
    private let versionComparator: @Sendable (Int, Int) -> AttachmentHistoryChangeFfi
    private let pagePauses: [Int: (entered: TestLatch, release: TestLatch)]
    private let pauseVersionRead: (entered: TestLatch, release: TestLatch)?
    private let ignorePauseCancellation: Bool

    var pageReadCount: Int { state.withLock { $0.pageReadCount } }
    var recordedCursors: [String?] { state.withLock { $0.recordedCursors } }
    var recordedQueries: [AccountAttachmentQueryFfi] { state.withLock { $0.recordedQueries } }

    init(
        responses: [AccountAttachmentHistoryClient.PageRead],
        versionReads: [AccountAttachmentHistoryClient.VersionBox] = [],
        versionComparator: @escaping @Sendable (Int, Int) -> AttachmentHistoryChangeFfi = { current, previous in
            current == previous ? .unchanged : .restartRequired
        },
        pauseFirstPage: (entered: TestLatch, release: TestLatch)? = nil,
        pausePageNumber: Int? = nil,
        pauseLatches: (entered: TestLatch, release: TestLatch)? = nil,
        pagePauses: [Int: (entered: TestLatch, release: TestLatch)] = [:],
        pauseVersionRead: (entered: TestLatch, release: TestLatch)? = nil,
        ignorePauseCancellation: Bool = false
    ) {
        self.state = Mutex(State(responses: responses, versionReads: versionReads))
        self.versionComparator = versionComparator
        var resolvedPauses = pagePauses
        if let pauseFirstPage {
            resolvedPauses[1] = pauseFirstPage
        } else if let pausePageNumber, let pauseLatches {
            resolvedPauses[pausePageNumber] = pauseLatches
        }
        self.pagePauses = resolvedPauses
        self.pauseVersionRead = pauseVersionRead
        self.ignorePauseCancellation = ignorePauseCancellation
    }

    var client: AccountAttachmentHistoryClient {
        AccountAttachmentHistoryClient(
            readPage: { _, query, _, cursorBox in
                let (response, shouldPause): (
                    AccountAttachmentHistoryClient.PageRead,
                    (entered: TestLatch, release: TestLatch)?
                ) = self.state.withLock { state in
                    state.pageReadCount += 1
                    state.recordedCursors.append(cursorBox?.raw as? String)
                    state.recordedQueries.append(query)
                    let next = state.responses.isEmpty ? .invalidQuery : state.responses.removeFirst()
                    if let pause = self.pagePauses[state.pageReadCount],
                       state.pausedPages.insert(state.pageReadCount).inserted {
                        return (next, pause)
                    }
                    return (next, nil)
                }
                if let shouldPause {
                    shouldPause.entered.signal()
                    if self.ignorePauseCancellation {
                        try? await shouldPause.release.wait()
                    } else {
                        try await shouldPause.release.wait()
                    }
                }
                return response
            },
            readVersion: { _ in
                let (nextVersion, shouldPause): (
                    AccountAttachmentHistoryClient.VersionBox,
                    (entered: TestLatch, release: TestLatch)?
                ) = self.state.withLock { state in
                    let next = state.versionReads.isEmpty ? version(1) : state.versionReads.removeFirst()
                    if !state.didPauseVersionRead, let pause = self.pauseVersionRead {
                        state.didPauseVersionRead = true
                        return (next, pause)
                    }
                    return (next, nil)
                }
                if let shouldPause {
                    shouldPause.entered.signal()
                    try await shouldPause.release.wait()
                }
                return nextVersion
            },
            compareVersion: { current, previous in
                guard let curr = current.raw as? Int, let prev = previous.raw as? Int else {
                    return .restartRequired
                }
                return self.versionComparator(curr, prev)
            }
        )
    }
}
