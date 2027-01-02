import Foundation
import os
import Testing
import MarmotKit
@testable import whitenoise_ios

@MainActor
struct AttachmentLibraryPagingModelTests {
    private struct Item: Identifiable, Equatable, Sendable {
        let id: String
    }

    private struct Scope: Equatable {
        let account: String
        let group: String
    }

    private enum Version: Sendable {
        case v(Int)
    }

    private actor StubSource {
        var pages: [AttachmentLibraryPageRead<Item>] = []
        var version: Int = 1
        var readPageCalls = 0
        var readVersionCalls = 0
        var onReadPage: (@Sendable () async -> Void)?

        func setPages(_ newPages: [AttachmentLibraryPageRead<Item>]) {
            pages = newPages
        }

        func setOnReadPage(_ hook: (@Sendable () async -> Void)?) {
            onReadPage = hook
        }

        private func nextPage() async throws -> AttachmentLibraryPageRead<Item> {
            readPageCalls += 1
            if let onReadPage {
                await onReadPage()
            }
            guard !pages.isEmpty else {
                throw AttachmentReadError.unavailable
            }
            return pages.removeFirst()
        }

        private func currentVersion() -> Version {
            readVersionCalls += 1
            return .v(version)
        }

        nonisolated func source() -> AttachmentLibraryPageSource<String, Item> {
            AttachmentLibraryPageSource(
                readPage: { _, _, _, _ in
                    try await self.nextPage()
                },
                readVersion: { _ in
                    .init(raw: await self.currentVersion())
                },
                compareVersion: { current, previous in
                    guard case .v(let cur)? = current.raw as? Version,
                          case .v(let prev)? = previous.raw as? Version else {
                        return .restartRequired
                    }
                    if cur == prev { return .unchanged }
                    return cur > prev ? .additions : .restartRequired
                }
            )
        }
    }

    private func makeModel(maxFilteredPageHops: Int = 2) -> AttachmentLibraryPagingModel<Item, Scope, String> {
        AttachmentLibraryPagingModel(pageLimit: 2, maxFilteredPageHops: maxFilteredPageHops)
    }

    @Test func dedupesItemsAndTracksEarliestExpiryAcrossPages() async {
        let stub = StubSource()
        await stub.setPages([
            .page(
                items: [Item(id: "a"), Item(id: "b")],
                version: .init(raw: Version.v(1)),
                nextCursor: .init(raw: "c1"),
                canLoadMore: true,
                nextExpiry: 500
            ),
            .page(
                items: [Item(id: "b"), Item(id: "c")],
                version: .init(raw: Version.v(1)),
                nextCursor: nil,
                canLoadMore: false,
                nextExpiry: 300
            ),
        ])
        let model = makeModel()
        let scope = Scope(account: "acc", group: "g1")

        await model.load(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() }
        )
        await model.load(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() },
            nextPage: true
        )

        #expect(model.items.map(\.id) == ["a", "b", "c"])
        #expect(model.nextExpiry == 300)
        #expect(!model.hasMore)
    }

    @Test func refreshVersionForcesReloadWhenNextExpiryIsReached() async {
        let stub = StubSource()
        await stub.setPages([
            .page(
                items: [Item(id: "old")],
                version: .init(raw: Version.v(1)),
                nextCursor: nil,
                canLoadMore: false,
                nextExpiry: 100
            ),
            .page(
                items: [Item(id: "fresh")],
                version: .init(raw: Version.v(1)),
                nextCursor: nil,
                canLoadMore: false,
                nextExpiry: nil
            ),
        ])
        let model = makeModel()
        let scope = Scope(account: "acc", group: "g1")

        await model.load(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() }
        )
        #expect(model.items.map(\.id) == ["old"])

        await model.refreshVersion(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() },
            nowSeconds: 99
        )
        #expect(await stub.readPageCalls == 1)
        #expect(await stub.readVersionCalls == 1)

        await model.refreshVersion(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() },
            nowSeconds: 100
        )
        #expect(await stub.readPageCalls == 2)
        #expect(model.items.map(\.id) == ["fresh"])
        #expect(model.nextExpiry == nil)
    }

    @Test func restartsOnceOnRestartRequiredAndNotifiesReset() async {
        let stub = StubSource()
        await stub.setPages([
            .page(
                items: [Item(id: "stale")],
                version: .init(raw: Version.v(2)),
                nextCursor: .init(raw: "c1"),
                canLoadMore: true,
                nextExpiry: 200
            ),
            .restartRequired,
            .page(
                items: [Item(id: "restarted")],
                version: .init(raw: Version.v(3)),
                nextCursor: nil,
                canLoadMore: false,
                nextExpiry: nil
            ),
        ])
        let model = makeModel()
        let scope = Scope(account: "acc", group: "g1")
        var resets = 0

        await model.load(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() },
            onPagesReset: { resets += 1 }
        )
        // Reset counter after initial scope establishment so we assert the restart retry itself.
        resets = 0
        await model.load(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() },
            nextPage: true,
            onPagesReset: { resets += 1 }
        )

        #expect(resets == 1)
        #expect(model.items.map(\.id) == ["restarted"])
        #expect(model.nextExpiry == nil)
    }

    @Test func defersVersionRefreshWhileLoadingAndRunsAfterCompletion() async throws {
        let stub = StubSource()
        let enteredPage = TestLatch()
        let releasePage = TestLatch()
        defer { releasePage.signal() }
        let didHoldFirstRead = OSAllocatedUnfairLock(initialState: false)
        await stub.setOnReadPage {
            let shouldHold = didHoldFirstRead.withLock { held in
                guard !held else { return false }
                held = true
                return true
            }
            if shouldHold {
                enteredPage.signal()
                await releasePage.hold()
            }
        }
        await stub.setPages([
            .page(
                items: [Item(id: "a")],
                version: .init(raw: Version.v(1)),
                nextCursor: nil,
                canLoadMore: false,
                nextExpiry: 500
            ),
            .page(
                items: [Item(id: "b")],
                version: .init(raw: Version.v(1)),
                nextCursor: nil,
                canLoadMore: false,
                nextExpiry: nil
            ),
        ])
        let model = makeModel()
        let scope = Scope(account: "acc", group: "g1")

        let loadTask = Task {
            await model.load(
                scope: scope,
                ownerScope: scope,
                accountRef: \.account,
                hasActiveAccount: true,
                query: { "g1" },
                errorMessage: "Failed",
                sourceProvider: { stub.source() }
            )
        }
        try await enteredPage.wait()
        await model.refreshVersion(
            scope: scope,
            ownerScope: scope,
            accountRef: \.account,
            hasActiveAccount: true,
            query: { "g1" },
            errorMessage: "Failed",
            sourceProvider: { stub.source() },
            nowSeconds: 500
        )
        #expect(await stub.readPageCalls == 1)
        releasePage.signal()
        await loadTask.value

        #expect(await stub.readPageCalls == 2)
        #expect(model.items.map(\.id) == ["b"])
    }
}
