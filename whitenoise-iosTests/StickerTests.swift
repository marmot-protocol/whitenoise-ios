import Foundation
import SwiftUI
import Synchronization
import Testing
import UIKit
import MarmotKit
@testable import whitenoise_ios

struct StickerPresentationTests {
    @Test func receivedStickersLoadByThemselvesOnlyFromInstalledPacksWhenPhotosMay() {
        func loads(isFromMe: Bool, packInstalled: Bool, autoDownloadImages: Bool, inPendingInvite: Bool = false) -> Bool {
            StickerLoadPolicy.loadsAutomatically(isFromMe: isFromMe, packInstalled: packInstalled,
                                                 autoDownloadImages: autoDownloadImages, inPendingInvite: inPendingInvite)
        }
        #expect(loads(isFromMe: true, packInstalled: false, autoDownloadImages: false))
        #expect(loads(isFromMe: false, packInstalled: true, autoDownloadImages: true))
        #expect(!loads(isFromMe: false, packInstalled: true, autoDownloadImages: false))
        #expect(!loads(isFromMe: false, packInstalled: false, autoDownloadImages: true))
    }

    /// An unaccepted invite loads no sticker by itself, not even one this
    /// account sent: loading contacts the pack author's server.
    @Test func noStickerLoadsByItselfInAPendingInvite() {
        #expect(!StickerLoadPolicy.loadsAutomatically(isFromMe: true, packInstalled: true, autoDownloadImages: true,
                                                      inPendingInvite: true))
    }

    /// When Chat Attachments is Off (including Lockdown Mode defaults), even an
    /// uncached own sticker waits for a tap rather than contacting the pack server.
    @Test func noStickerLoadsByItselfWhenAttachmentScopeIsOff() {
        #expect(!StickerLoadPolicy.loadsAutomatically(isFromMe: true, packInstalled: true, autoDownloadImages: true,
                                                      inPendingInvite: false, attachmentScopeOff: true))
    }

    @Test func aStickerStandsAloneOnlyWhenItsMessageCarriesNothingElse() {
        #expect(StickerBubbleLayout.standsAlone(plaintext: "", hasReply: false, hasMedia: false))
        #expect(StickerBubbleLayout.standsAlone(plaintext: " \n", hasReply: false, hasMedia: false))
        #expect(!StickerBubbleLayout.standsAlone(plaintext: "hello", hasReply: false, hasMedia: false))
        #expect(!StickerBubbleLayout.standsAlone(plaintext: "", hasReply: true, hasMedia: false))
        #expect(!StickerBubbleLayout.standsAlone(plaintext: "", hasReply: false, hasMedia: true))
    }

    @Test func labelsUseOnlyAShortEmojiAndSanitizeDescriptions() {
        let generic = StickerLoadPolicy.label(emoji: nil)
        #expect(!generic.isEmpty)
        #expect(StickerLoadPolicy.label(emoji: "😀").contains("😀"))
        #expect(StickerLoadPolicy.label(emoji: "not an emoji") == generic)
        #expect(StickerLoadPolicy.label(emoji: String(repeating: "😀", count: 20)) == generic)

        let long = StickerLoadPolicy.accessibilityLabel(alt: String(repeating: "a", count: 500), emoji: nil)
        #expect(long.count < 200)
        #expect(!StickerLoadPolicy.accessibilityLabel(alt: "cat\u{202E}waving", emoji: nil).contains("\u{202E}"))
        #expect(StickerLoadPolicy.accessibilityLabel(alt: "  ", emoji: nil) == generic)
    }

    @Test func discoveryLeavesOutInstalledAndEmptyPacks() {
        let installed = stickerPack("mine", installed: true)
        let listedElsewhere = stickerPack("other")
        let empty = stickerPack("empty", stickers: [])
        let fresh = stickerPack("fresh")
        let found = StickerPackPresentation.discoverable([installed, listedElsewhere, empty, fresh],
                                                         installed: [listedElsewhere.coordinate])
        #expect(found.map(\.coordinate) == [fresh.coordinate])
    }

    @Test func aFailedRefreshNeverReadsAsNoPacks() {
        typealias P = StickerPackPresentation
        #expect(P.discoveryState(isLoading: false, packCount: 0, search: "", syncError: "offline")
                == .unreachable(message: "offline"))
        #expect(P.discoveryState(isLoading: false, packCount: 0, search: "", syncError: nil) == .noneOnRelays)
        #expect(P.discoveryState(isLoading: false, packCount: 0, search: " cats ", syncError: nil) == .noMatches)
        #expect(P.discoveryState(isLoading: true, packCount: 0, search: "", syncError: nil) == .loading)
        // Cached packs stay listed while loading or after a failed refresh.
        #expect(P.discoveryState(isLoading: true, packCount: 2, search: "", syncError: "offline") == .packs)
    }

    @Test func lookupInputIsTrimmedAndBounded() {
        #expect(StickerPackPresentation.lookupInput("  naddr1abc \n") == "naddr1abc")
        #expect(StickerPackPresentation.lookupInput("   ") == nil)
        #expect(StickerPackPresentation.lookupInput(String(repeating: "a", count: 5_000)) == nil)
    }

    @Test func packTextIsSanitizedAndBounded() {
        #expect(StickerPackPresentation.title(stickerPack(title: "  ")) == StickerPackPresentation.title(stickerPack(title: "")))
        #expect(!StickerPackPresentation.title(stickerPack(title: "")).isEmpty)
        #expect(StickerPackPresentation.title(stickerPack(title: String(repeating: "x", count: 300))).count <= 80)
        var pack = stickerPack()
        pack.description = "  "
        #expect(StickerPackPresentation.description(pack) == nil)
        pack.description = String(repeating: "d", count: 2_000)
        #expect((StickerPackPresentation.description(pack)?.count ?? 0) <= 500)
    }
}

@MainActor
struct StickerAssetStoreTests {
    @MainActor final class Harness {
        var scope: LibraryScope? = LibraryScope(accountRef: "alice", runtimeGeneration: 1)
        var fetches: [(String, StickerRefFfi)] = []
        var fetchError: Error?
        var decodeSucceeds = true
        var gate: CheckedContinuation<Void, Never>?
        var holds = false
        var downloadByteLimit = 1_000
        let notificationCenter = NotificationCenter()

        lazy var store = StickerAssetStore(
            scopeProvider: { [weak self] in self?.scope },
            fetch: { [weak self] accountRef, ref in
                guard let self else { throw CancellationError() }
                self.fetches.append((accountRef, ref))
                if self.holds { await withCheckedContinuation { self.gate = $0 } }
                if let error = self.fetchError { throw error }
                return StickerAssetFfi(sticker: sticker(ref.shortcode, pack: ref.packCoordinate, sha: ref.plaintextSha256),
                                       bytes: Data("png".utf8))
            },
            decode: { [weak self] _, _ in
                guard self?.decodeSucceeds == true else { return nil }
                return UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).image { _ in }
            },
            downloadByteLimit: downloadByteLimit,
            notificationCenter: notificationCenter
        )
    }

    let wave = StickerKey(sticker("wave"))

    @Test func stickerTapAppliesToOneTaskAndOneRuntimeOnly() {
        let scope = LibraryScope(accountRef: "alice", runtimeGeneration: 1)
        let resumed = LibraryScope(accountRef: "alice", runtimeGeneration: 2)
        var request = StickerLoadRequest()
        request.request(wave, scope: scope)
        let first = request.sequence
        let tapped = request.consume(wave, scope: scope, sequence: first)
        let replay = request.consume(wave, scope: scope, sequence: first)
        #expect(tapped)
        #expect(!replay)
        request.request(wave, scope: scope)
        let second = request.sequence
        let stale = request.consume(wave, scope: scope, sequence: first)
        let afterResume = request.consume(wave, scope: resumed, sequence: second)
        let afterReturn = request.consume(wave, scope: scope, sequence: second)
        #expect(!stale)
        #expect(!afterResume)
        #expect(!afterReturn)
    }

    @Test func loadedImagesAreCachedPerAccount() async throws {
        let harness = Harness()
        let first = try #require(await harness.store.image(for: wave))
        #expect(first.sticker.shortcode == "wave")
        #expect(harness.store.cached(wave)?.image === first.image)
        _ = await harness.store.image(for: wave)
        #expect(harness.fetches.count == 1)
        #expect(harness.fetches.first?.0 == "alice")
        #expect(harness.fetches.first?.1 == wave.ref)

        harness.scope = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        #expect(harness.store.cached(wave) == nil)
        #expect(!harness.store.isDownloaded(wave))
        _ = await harness.store.image(for: wave)
        #expect(harness.fetches.last?.0 == "bob")
    }

    /// The app leaves the foreground, and comes back with a new runtime.
    @Test func aStickerIsDownloadedOnceForAsLongAsItsAccountIsActive() async {
        let harness = Harness()
        #expect(!harness.store.isDownloaded(wave))
        _ = await harness.store.image(for: wave)

        harness.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(harness.store.cached(wave) == nil)
        harness.scope = LibraryScope(accountRef: "alice", runtimeGeneration: 2)
        #expect(harness.store.isDownloaded(wave))
        #expect(await harness.store.image(for: wave) != nil)
        #expect(harness.fetches.count == 1)

        harness.store.clear()
        #expect(!harness.store.isDownloaded(wave))
    }

    /// A sticker that waits for a tap must not reach its server without one.
    @Test func aStickerThatMayNotBeDownloadedIsOnlyShownFromMemory() async {
        let harness = Harness()
        #expect(await harness.store.image(for: wave, mayDownload: false) == nil)
        #expect(harness.fetches.isEmpty)
        #expect(!harness.store.hasFailed(wave))

        _ = await harness.store.image(for: wave)
        harness.notificationCenter.post(name: UIApplication.didEnterBackgroundNotification, object: nil)
        #expect(await harness.store.image(for: wave, mayDownload: false) != nil)
        #expect(harness.fetches.count == 1)
    }

    @Test func allChatsOfAnAccountShareOneStoreUntilItSignsOut() async {
        let harness = Harness()
        let appState = AppState.test()
        appState.activeAccountRef = "alice"
        appState.stickerAssets = harness.store
        for id in ["aa", "bb"] {
            let chat = ConversationViewModel(appState: appState, group: group(name: id, id: hex(id)))
            #expect(await chat.stickerAssets?.image(for: wave) != nil)
        }
        #expect(harness.fetches.count == 1)

        // Signing out clears the selection in the account store itself.
        appState.accountStore.requestProfileSelection()
        appState.activeAccountRef = "alice"
        #expect(!harness.store.isDownloaded(wave))
    }

    @Test func theOldestDownloadsMakeRoomForNewOnes() async {
        let harness = Harness()
        harness.downloadByteLimit = 2 * Data("png".utf8).count
        let names = ["one", "two", "three"].map { StickerKey(sticker($0)) }
        for name in names { _ = await harness.store.image(for: name) }
        #expect(names.map(harness.store.isDownloaded) == [false, true, true])
    }

    @Test func aFailureIsNotRetriedUntilAnExplicitRetry() async {
        let harness = Harness()
        harness.fetchError = MarmotKitError.StickerNetwork(details: "offline")
        #expect(await harness.store.image(for: wave) == nil)
        #expect(harness.store.hasFailed(wave))
        #expect(await harness.store.image(for: wave) == nil)
        #expect(harness.fetches.count == 1)

        harness.fetchError = nil
        #expect(await harness.store.retry(wave) != nil)
        #expect(harness.fetches.count == 2)
        #expect(!harness.store.hasFailed(wave))
    }

    @Test func undecodableBytesCountAsAFailure() async {
        let harness = Harness()
        harness.decodeSucceeds = false
        #expect(await harness.store.image(for: wave) == nil)
        #expect(harness.store.hasFailed(wave))
    }

    @Test func concurrentRequestsShareOneDownload() async throws {
        let harness = Harness()
        harness.holds = true
        async let first = harness.store.image(for: wave)
        async let second = harness.store.image(for: wave)
        try await eventually { harness.gate != nil }
        harness.gate?.resume()
        let results = await [first, second]
        #expect(results.allSatisfy { $0 != nil })
        #expect(harness.fetches.count == 1)
    }

    @Test func aResultArrivingAfterAnAccountSwitchIsDropped() async throws {
        let harness = Harness()
        harness.holds = true
        async let result = harness.store.image(for: wave)
        try await eventually { harness.gate != nil }
        harness.scope = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        harness.store.clear()
        // Back before it arrives.
        harness.scope = LibraryScope(accountRef: "alice", runtimeGeneration: 1)
        harness.gate?.resume()
        #expect(await result == nil)
        #expect(harness.store.cached(wave) == nil)
        #expect(!harness.store.isDownloaded(wave))
        #expect(!harness.store.hasFailed(wave))
    }

    @Test func cachedIfSyncedReturnsWarmHitsWithoutMutatingOrCrossingScope() async throws {
        let harness = Harness()
        #expect(harness.store.cachedIfSynced(wave) == nil)

        let loaded = try #require(await harness.store.image(for: wave))
        #expect(harness.store.cachedIfSynced(wave)?.image === loaded.image)
        #expect(harness.fetches.count == 1)

        harness.scope = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        #expect(harness.store.cachedIfSynced(wave) == nil)
        #expect(harness.fetches.count == 1)

        // Returning to the previously synced scope still sees the entry because
        // `cachedIfSynced` never mutated or cleared the store.
        harness.scope = LibraryScope(accountRef: "alice", runtimeGeneration: 1)
        #expect(harness.store.cachedIfSynced(wave)?.image === loaded.image)
    }
}

@MainActor
struct StickerLibraryTests {
    @MainActor final class Harness {
        var scope: LibraryScope? = LibraryScope(accountRef: "alice", runtimeGeneration: 1)
        var installed: [StickerPackFfi] = [stickerPack("mine", installed: true)]
        var discovered: [StickerPackFfi] = [stickerPack("fresh")]
        var syncs = 0
        var syncError: Error?
        var syncGate: CheckedContinuation<Void, Never>?
        var holdsSync = false
        var reads = 0
        var installs: [String] = []
        var installInputs: [String] = []
        var uninstalls: [String] = []
        var failingInstalls: Set<String> = []
        var holdsNextInstall = false
        var failsReads = false
        var installGate: CheckedContinuation<Void, Never>?
        private let resources = AppStateTestResources()
        lazy var ledger = StickerDefaultPackLedger(defaults: resources.makeDefaults("StickerDefaultPacks"))

        lazy var library = StickerLibrary(
            scopeProvider: { [weak self] in self?.scope },
            packs: { [weak self] _, installedOnly, _ in
                guard let self else { return [] }
                self.reads += 1
                if self.failsReads { throw MarmotKitError.StickerNetwork(details: "offline") }
                return installedOnly ? self.installed : self.installed + self.discovered
            },
            sync: { [weak self] _ in
                guard let self else { return }
                self.syncs += 1
                if self.holdsSync { await withCheckedContinuation { self.syncGate = $0 } }
                if let error = self.syncError { throw error }
            },
            fetchPack: { _, _ in stickerPack("linked") },
            install: { [weak self] _, rawInput in
                guard let self else { throw CancellationError() }
                self.installInputs.append(rawInput)
                // A default install is a Sonar link; record the pack it names.
                let input = URLComponents(string: rawInput)?.queryItems?.first { $0.name == "a" }?.value ?? rawInput
                self.installs.append(input)
                if self.holdsNextInstall {
                    self.holdsNextInstall = false
                    await withCheckedContinuation { self.installGate = $0 }
                }
                if self.failingInstalls.contains(input) { throw MarmotKitError.StickerNetwork(details: "offline") }
                var pack = self.discovered.first { $0.coordinate == input } ?? stickerPack("linked")
                pack.coordinate = input
                pack.installed = true
                self.installed.append(pack)
                return pack
            },
            uninstall: { [weak self] _, input in
                self?.uninstalls.append(input)
                self?.installed.removeAll { $0.coordinate == input }
            },
            shareLink: { [weak self] _, coordinate in
                if let next = self?.scopeDuringShareLink { self?.scope = next }
                return "https://sonar.example/p/\(coordinate)"
            },
            defaultPackLedger: ledger
        )
        var scopeDuringShareLink: LibraryScope?
    }

    @Test func aShareLinkIsOnlyGivenToTheAccountThatAskedForIt() async throws {
        let harness = Harness()
        let pack = harness.installed[0]
        #expect(try await harness.library.shareURL(for: pack).absoluteString == "https://sonar.example/p/\(pack.coordinate)")

        harness.scopeDuringShareLink = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        await #expect(throws: CancellationError.self) { try await harness.library.shareURL(for: pack) }
        harness.scope = nil
        await #expect(throws: CancellationError.self) { try await harness.library.shareURL(for: pack) }
    }

    @Test func installedPacksLoadOncePerAccount() async {
        let harness = Harness()
        let mine = harness.installed[0].coordinate
        #expect(!harness.library.isInstalled(mine))
        await harness.library.loadInstalledIfNeeded()
        await harness.library.loadInstalledIfNeeded()
        #expect(harness.reads == 1)
        #expect(harness.library.isInstalled(mine))

        harness.scope = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        #expect(!harness.library.isInstalled(mine))
        await harness.library.loadInstalledIfNeeded()
        #expect(harness.reads == 2)
    }

    @Test func aViewThatAsksBeforeTheFirstLoadIsToldWhenItLands() async {
        let harness = Harness()
        let mine = harness.installed[0].coordinate
        let changed = Mutex(false)
        // A timeline sticker asks before anything has set the library's scope.
        withObservationTracking {
            _ = harness.library.isInstalled(mine)
        } onChange: {
            changed.withLock { $0 = true }
        }
        await harness.library.loadInstalledIfNeeded()
        #expect(changed.withLock { $0 })
        #expect(harness.library.isInstalled(mine))
    }

    @Test func syncRunsOncePerAccountUnlessForced() async throws {
        let harness = Harness()
        try await harness.library.sync()
        try await harness.library.sync()
        #expect(harness.syncs == 1)
        try await harness.library.sync(force: true)
        #expect(harness.syncs == 2)
    }

    @Test func aCallerArrivingMidSyncWaitsForItsOutcome() async throws {
        let harness = Harness()
        harness.holdsSync = true
        harness.syncError = MarmotKitError.StickerNetwork(details: "offline")
        let library = harness.library
        let first = Task { try await library.sync() }
        try await eventually { harness.syncGate != nil }
        let second = Task { try await library.sync() }
        await Task.yield()
        harness.syncGate?.resume()
        await #expect(throws: MarmotKitError.self) { try await first.value }
        await #expect(throws: MarmotKitError.self) { try await second.value }
        #expect(harness.syncs == 1)

        // A failed sync is retried by the next caller.
        harness.holdsSync = false
        harness.syncError = nil
        try await harness.library.sync()
        #expect(harness.syncs == 2)
    }

    @Test func installAndUninstallUpdateTheInstalledList() async throws {
        let harness = Harness()
        await harness.library.loadInstalledIfNeeded()
        let fresh = try #require(try await harness.library.discover(search: nil).first)
        #expect(!harness.library.installed.contains { $0.coordinate == fresh.coordinate })

        try await harness.library.install(fresh)
        #expect(harness.installs == [fresh.coordinate])
        #expect(harness.library.isInstalled(fresh.coordinate))
        #expect(try await harness.library.discover(search: nil).isEmpty)

        try await harness.library.uninstall(fresh)
        #expect(harness.uninstalls == [fresh.coordinate])
        #expect(!harness.library.isInstalled(fresh.coordinate))
    }

    /// Add turns into Remove in the same place, so a second tap could take the pack away again.
    @available(iOS 26.0, *)
    @Test func aPacksPageAddsAtOnceAndAsksBeforeRemoving() async throws {
        let harness = Harness()
        let pack = harness.discovered[0]
        await harness.library.loadInstalledIfNeeded()
        let screen = UIHostingController(rootView: NavigationStack {
            StickerPackDetailView(library: harness.library, pack: pack)
        })
        try await withHostedWindow(screen) { window in
            try await pressBarButton(L10n.string("Add"), in: window)
            try await eventually { harness.installs == [pack.coordinate] }

            try await pressBarButton(L10n.string("Remove"), in: window)
            try await eventually { screen.presentedViewController != nil || !harness.uninstalls.isEmpty }
            #expect((screen.presentedViewController as? UIAlertController)?.title == L10n.string("Remove this sticker pack?"))
        }
        #expect(harness.uninstalls.isEmpty)
    }

    private func pressBarButton(_ title: String, in window: UIWindow) async throws {
        func buttons(in view: UIView) -> [UIBarButtonItem] {
            guard let bar = view as? UINavigationBar else { return view.subviews.flatMap(buttons) }
            return bar.topItem?.trailingItemGroups.flatMap(\.barButtonItems) ?? []
        }
        var button: UIBarButtonItem?
        try await eventually {
            window.layoutIfNeeded()
            button = buttons(in: window).first { $0.title == title }
            return button != nil
        }
        let action = try #require(button?.action)
        #expect(UIApplication.shared.sendAction(action, to: button?.target, from: button, for: nil))
    }

    @Test func eachAccountGetsTheDefaultPacksOnce() async throws {
        let harness = Harness()
        let defaults = StickerDefaultPacks.coordinates
        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs == defaults)
        #expect(harness.installInputs == defaults.map(StickerDefaultPacks.installInput(for:)))
        #expect(defaults.allSatisfy { harness.library.isInstalled($0) })

        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs == defaults)

        harness.scope = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        harness.installed = []
        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs == defaults + defaults)
    }

    @Test func defaultPackInstallsAskWhiteNoiseRelaysWhateverTheAccountUses() throws {
        for coordinate in StickerDefaultPacks.coordinates {
            let link = try #require(URLComponents(string: StickerDefaultPacks.installInput(for: coordinate)))
            let items = link.queryItems ?? []
            #expect(link.scheme == "https")
            #expect(items.filter { $0.name == "a" }.map(\.value) == [coordinate])
            #expect(Set(items.filter { $0.name == "relay" }.compactMap(\.value)) == Set(AppContainerConfig.seedRelays))
        }
    }

    @Test func aRemovedDefaultPackStaysRemoved() async throws {
        let harness = Harness()
        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        let marmot = try #require(harness.library.installed.first { $0.coordinate == StickerDefaultPacks.coordinates[1] })
        try await harness.library.uninstall(marmot)

        await harness.library.installDefaultPacksIfNeeded()
        #expect(!harness.library.isInstalled(marmot.coordinate))
        #expect(harness.installs == StickerDefaultPacks.coordinates)
    }

    @Test func aDefaultPackAlreadyOnTheRelayListIsNotInstalledAgainOrRestored() async throws {
        let harness = Harness()
        var originals = stickerPack("white-noise-originals", installed: true)
        originals.coordinate = StickerDefaultPacks.coordinates[0]
        harness.installed.append(originals)

        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs == [StickerDefaultPacks.coordinates[1]])

        try await harness.library.uninstall(originals)
        await harness.library.installDefaultPacksIfNeeded()
        #expect(!harness.library.isInstalled(originals.coordinate))
        #expect(harness.installs == [StickerDefaultPacks.coordinates[1]])
    }

    @Test func aDefaultPackThatFailedToInstallIsTriedAgain() async throws {
        let harness = Harness()
        let marmot = StickerDefaultPacks.coordinates[1]
        harness.failingInstalls = [marmot]
        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.library.isInstalled(StickerDefaultPacks.coordinates[0]))
        #expect(!harness.library.isInstalled(marmot))

        harness.failingInstalls = []
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.library.isInstalled(marmot))
        #expect(harness.installs == StickerDefaultPacks.coordinates + [marmot])
    }

    @Test func noDefaultPackIsInstalledUntilASyncSucceeds() async throws {
        let harness = Harness()
        harness.syncError = MarmotKitError.StickerNetwork(details: "offline")
        try? await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs.isEmpty)

        harness.syncError = nil
        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs == StickerDefaultPacks.coordinates)
    }

    @Test func anAccountSwitchStopsTheRemainingDefaultInstalls() async throws {
        let harness = Harness()
        try await harness.library.sync()
        harness.holdsNextInstall = true
        let library = harness.library
        let installing = Task { await library.installDefaultPacksIfNeeded() }
        try await eventually { harness.installGate != nil }

        harness.scope = LibraryScope(accountRef: "bob", runtimeGeneration: 1)
        harness.installGate?.resume()
        await installing.value
        #expect(harness.installs == [StickerDefaultPacks.coordinates[0]])
    }

    @Test func aDefaultPackRemovedBeforeItWasRecordedIsNotInstalledAgain() async throws {
        let harness = Harness()
        var originals = stickerPack("white-noise-originals", installed: true)
        originals.coordinate = StickerDefaultPacks.coordinates[0]
        harness.installed.append(originals)
        await harness.library.loadInstalledIfNeeded()
        try await harness.library.uninstall(originals)

        try await harness.library.sync()
        await harness.library.installDefaultPacksIfNeeded()
        #expect(harness.installs == [StickerDefaultPacks.coordinates[1]])
        #expect(!harness.library.isInstalled(originals.coordinate))
    }

    @Test func aFailedReloadAfterInstallingDefaultsIsRetriedOnTheNextOpen() async throws {
        let harness = Harness()
        try await harness.library.sync()
        harness.failsReads = true
        await harness.library.installDefaultPacksIfNeeded()
        #expect(!harness.library.isInstalled(StickerDefaultPacks.coordinates[0]))

        harness.failsReads = false
        await harness.library.loadInstalledIfNeeded()
        #expect(StickerDefaultPacks.coordinates.allSatisfy { harness.library.isInstalled($0) })
    }
}
