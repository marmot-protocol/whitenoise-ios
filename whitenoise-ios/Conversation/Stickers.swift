import Combine
import Observation
import UIKit
import MarmotKit

// Sonar sticker packs (kind 30031) are public Nostr events. A sticker message
// is a kind-9 with empty content and a `sticker` tag naming the pack, the
// shortcode and the image's SHA-256. MDK authorizes and validates every
// image; its bytes come from a public URL the pack's author chose, so loading
// one discloses this device's IP address to that server.

/// One sticker's immutable identity: pack, shortcode and image hash.
nonisolated struct StickerKey: Hashable, Sendable {
    let packCoordinate: String
    let shortcode: String
    let plaintextSha256: String

    init(_ ref: StickerRefFfi) {
        packCoordinate = ref.packCoordinate
        shortcode = ref.shortcode
        plaintextSha256 = ref.plaintextSha256
    }

    init(_ sticker: StickerFfi) {
        packCoordinate = sticker.packCoordinate
        shortcode = sticker.shortcode
        plaintextSha256 = sticker.plaintextSha256
    }

    var ref: StickerRefFfi {
        StickerRefFfi(packCoordinate: packCoordinate, shortcode: shortcode, plaintextSha256: plaintextSha256)
    }
}

nonisolated enum StickerBubbleLayout {
    /// A sticker replaces the bubble only when its kind-9 carries nothing
    /// else. MDK reads the sticker tag independently of the content, so a
    /// caption, reply quote or attachment beside it must still show.
    static func standsAlone(plaintext: String, hasReply: Bool, hasMedia: Bool) -> Bool {
        !hasReply && !hasMedia && plaintext.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }
}

nonisolated enum StickerLoadPolicy {
    /// Whether a sticker in the timeline loads without a tap. Loading contacts
    /// the pack author's server, so a received sticker loads by itself only
    /// from a pack the person installed, and only while Photos auto-download
    /// allows it. Their own stickers were already loaded to send them. Nothing
    /// loads by itself in an invite the person hasn't accepted.
    static func loadsAutomatically(isFromMe: Bool, packInstalled: Bool, autoDownloadImages: Bool,
                                   inPendingInvite: Bool, attachmentScopeOff: Bool = false) -> Bool {
        guard !inPendingInvite, !attachmentScopeOff else { return false }
        return isFromMe || (packInstalled && autoDownloadImages)
    }

    /// The text that stands in for a sticker: its emoji when the pack names
    /// one, otherwise the generic label. Peer-controlled, so sanitized and
    /// bounded to one grapheme-sized run.
    static func label(emoji: String?) -> String {
        let trimmed = ContentSanitizer.messageBody(emoji ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 4, trimmed.unicodeScalars.contains(where: \.properties.isEmojiPresentation)
        else { return L10n.string("Sticker") }
        return L10n.formatted("%@ Sticker", trimmed)
    }

    /// The spoken description of a sticker.
    static func accessibilityLabel(alt: String?, emoji: String?) -> String {
        let alt = ContentSanitizer.messageBody(alt ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !alt.isEmpty else { return label(emoji: emoji) }
        return L10n.formatted("Sticker: %@", String(alt.prefix(120)))
    }
}

nonisolated enum StickerPackPresentation {
    /// Packs to offer for discovery: those not installed, in MDK's order.
    static func discoverable(_ packs: [StickerPackFfi], installed: Set<String>) -> [StickerPackFfi] {
        packs.filter { !$0.installed && !installed.contains($0.coordinate) && !$0.stickers.isEmpty }
    }

    /// A pasted link, coordinate or `naddr`, or nil when there is nothing to
    /// look up. MDK parses and validates it; this only trims and bounds it.
    static func lookupInput(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.utf8.count <= 2_048 else { return nil }
        return trimmed
    }

    static func title(_ pack: StickerPackFfi) -> String {
        let title = ContentSanitizer.messageBody(pack.title).trimmingCharacters(in: .whitespacesAndNewlines)
        return title.isEmpty ? L10n.string("Sticker Pack") : String(title.prefix(80))
    }

    static func description(_ pack: StickerPackFfi) -> String? {
        let text = ContentSanitizer.messageBody(pack.description ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : String(text.prefix(500))
    }

    enum DiscoveryState: Equatable {
        case loading
        case packs
        /// The relays answered and hold no packs.
        case noneOnRelays
        case noMatches
        /// Relays couldn't be reached and nothing is cached to show.
        case unreachable(message: String)
    }

    /// What the Discover section shows. Cached packs stay listed when a
    /// refresh fails; a failed refresh never reads as "there are none".
    static func discoveryState(isLoading: Bool, packCount: Int, search: String,
                               syncError: String?) -> DiscoveryState {
        if packCount > 0 { return .packs }
        if isLoading { return .loading }
        if let syncError { return .unreachable(message: syncError) }
        let searching = !search.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        return searching ? .noMatches : .noneOnRelays
    }

    static func summary(_ pack: StickerPackFfi) -> String {
        L10n.plural("%lld stickers", Int64(pack.stickers.count))
    }
}

/// White Noise's own packs, which every account starts with installed so the
/// picker has stickers without a trip to the pack browser. They are published
/// by the White Noise account that also publishes the `white-noise` emoji set.
nonisolated enum StickerDefaultPacks {
    static let authorPubkeyHex = "75d737c3472471029c44876b330d2284288a42779b591a2ed4daa1c6c07efaf7"
    static let coordinates = [
        "30031:\(authorPubkeyHex):white-noise-originals",
        "30031:\(authorPubkeyHex):marmot",
    ]

    /// The default packs live on White Noise's relays, which an imported
    /// account's own relay list may not include. MDK fetches an install from
    /// the account's relays plus the input's hints, so each default install
    /// is a Sonar link naming those relays.
    private static let sonarLinkBase = "https://sonarprivacy.xyz/stickers"

    static func installInput(for coordinate: String) -> String {
        guard var components = URLComponents(string: sonarLinkBase) else { return coordinate }
        components.queryItems = [URLQueryItem(name: "a", value: coordinate)]
            + AppContainerConfig.seedRelays.map { URLQueryItem(name: "relay", value: $0) }
        return components.string ?? coordinate
    }

    /// Default packs this account still needs, in order. A pack that was
    /// installed for it once is never offered again, so removing one sticks.
    static func toInstall(installed: Set<String>, offered: Set<String>) -> [String] {
        coordinates.filter { !installed.contains($0) && !offered.contains($0) }
    }
}

/// Which default packs each account on this device has already had installed.
/// MDK's installed list can't tell "never had it" from "removed it", so this
/// is what keeps a removed default pack from coming back.
nonisolated struct StickerDefaultPackLedger {
    private let defaults: UserDefaults
    private static let keyPrefix = "stickers.defaultPacksOffered."

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    func offered(accountRef: String) -> Set<String> {
        Set(defaults.stringArray(forKey: Self.keyPrefix + accountRef) ?? [])
    }

    func record(_ coordinates: Set<String>, accountRef: String) {
        guard !coordinates.isEmpty else { return }
        let merged = offered(accountRef: accountRef).union(coordinates)
        defaults.set(merged.sorted(), forKey: Self.keyPrefix + accountRef)
    }

    /// A removed profile that is added again starts as on a new device.
    func clear(accountRef: String) {
        defaults.removeObject(forKey: Self.keyPrefix + accountRef)
    }
}

/// Loads sticker images for the active account and keeps them for all its chats.
///
/// MDK keeps no copy, and each download shows this device's IP address to the
/// pack's server. So what was downloaded stays in memory until the account
/// changes. Decoded images are far larger and go when the app leaves the
/// foreground. Concurrent requests for one sticker share one download. A failed
/// load stays failed until an explicit retry, so a broken sticker never
/// re-dials its server from scrolling.
@MainActor
final class StickerAssetStore {
    typealias Fetch = @MainActor (_ accountRef: String, _ ref: StickerRefFfi) async throws -> StickerAssetFfi
    typealias Decode = @MainActor (Data, Int) async -> UIImage?

    struct Loaded {
        let image: UIImage
        let sticker: StickerFfi
    }

    /// Values by sticker. The oldest go once their total cost passes the limit.
    private struct Bounded<Value> {
        let limit: Int
        private var values: [StickerKey: (value: Value, cost: Int)] = [:]
        private var order: [StickerKey] = []
        private var cost = 0

        init(limit: Int) { self.limit = limit }

        subscript(sticker: StickerKey) -> Value? { values[sticker]?.value }

        mutating func insert(_ value: Value, for sticker: StickerKey, cost newCost: Int) {
            if let replaced = values.updateValue((value, newCost), forKey: sticker) {
                cost -= replaced.cost
            } else {
                order.append(sticker)
            }
            cost += newCost
            while cost > limit, let oldest = order.first {
                order.removeFirst()
                cost -= values.removeValue(forKey: oldest)?.cost ?? 0
            }
        }

        mutating func removeAll() { self = Bounded(limit: limit) }
    }

    static let imageLimit = 96
    /// Large enough for a timeline sticker at 3x.
    static let pixelSize = 480

    private let scopeProvider: @MainActor () -> LibraryScope?
    private let fetch: Fetch
    private let decode: Decode
    private var scope: LibraryScope?
    private var images = Bounded<Loaded>(limit: StickerAssetStore.imageLimit)
    private var downloads: Bounded<StickerAssetFfi>
    private var failures: Set<StickerKey> = []
    private var inFlight: [StickerKey: Task<Loaded?, Never>] = [:]
    /// Moves on when loads under way no longer count.
    private var epoch = 0
    private var memoryObserver: AnyCancellable?

    init(
        scopeProvider: @escaping @MainActor () -> LibraryScope?,
        fetch: @escaping Fetch,
        decode: @escaping Decode = { data, pixelSize in
            await MessageMediaThumbnailDecoder.image(data: data, maxPixelSize: pixelSize, scale: 3)
        },
        downloadByteLimit: Int = 16 * 1024 * 1024,
        notificationCenter: NotificationCenter = .default
    ) {
        self.scopeProvider = scopeProvider
        self.fetch = fetch
        self.decode = decode
        downloads = Bounded(limit: downloadByteLimit)
        memoryObserver = notificationCenter.publisher(for: UIApplication.didEnterBackgroundNotification)
            .merge(with: notificationCenter.publisher(for: UIApplication.didReceiveMemoryWarningNotification))
            .sink { [weak self] _ in MainActor.assumeIsolated { self?.images.removeAll() } }
    }

    var currentScope: LibraryScope? {
        scopeProvider()
    }

    /// Read-only cache lookup for SwiftUI view bodies. Never mutates store state;
    /// returns nil if the account has changed since the store last looked.
    func cachedIfSynced(_ sticker: StickerKey) -> Loaded? {
        guard let scope, scopeProvider()?.accountRef == scope.accountRef else { return nil }
        return images[sticker]
    }

    func cached(_ sticker: StickerKey) -> Loaded? {
        guard syncedScope() != nil else { return nil }
        return images[sticker]
    }

    /// Whether the sticker can be shown without contacting its server.
    func isDownloaded(_ sticker: StickerKey) -> Bool {
        syncedScope() != nil && downloads[sticker] != nil
    }

    func hasFailed(_ sticker: StickerKey) -> Bool {
        syncedScope() != nil && failures.contains(sticker)
    }

    /// The sticker's image, downloading it unless it already failed. Without
    /// `mayDownload` it never contacts the sticker's server.
    func image(for sticker: StickerKey, mayDownload: Bool = true) async -> Loaded? {
        guard let scope = syncedScope() else { return nil }
        if let cached = images[sticker] { return cached }
        guard mayDownload ? !failures.contains(sticker) : downloads[sticker] != nil else { return nil }
        return await load(sticker, in: scope)
    }

    /// Clears an earlier failure and downloads again, for an explicit tap.
    func retry(_ sticker: StickerKey) async -> Loaded? {
        guard syncedScope() != nil else { return nil }
        failures.remove(sticker)
        return await image(for: sticker)
    }

    func clear() {
        images.removeAll()
        downloads.removeAll()
        endLoads()
    }

    private func endLoads() {
        failures.removeAll()
        inFlight.values.forEach { $0.cancel() }
        inFlight.removeAll()
        epoch += 1
    }

    private func load(_ sticker: StickerKey, in scope: LibraryScope) async -> Loaded? {
        let epoch = epoch
        // Taken now: another download may push it out before the task runs.
        let downloaded = downloads[sticker]
        let task = inFlight[sticker] ?? Task {
            var file = downloaded
            if file == nil {
                file = try? await fetch(scope.accountRef, sticker.ref)
                if let file, epoch == self.epoch { downloads.insert(file, for: sticker, cost: file.bytes.count) }
            }
            guard let file, let image = await decode(file.bytes, Self.pixelSize) else { return nil }
            return Loaded(image: image, sticker: file.sticker)
        }
        inFlight[sticker] = task
        let loaded = await task.value
        guard syncedScope() == scope, epoch == self.epoch else { return nil }
        inFlight[sticker] = nil
        if let loaded {
            images.insert(loaded, for: sticker, cost: 1)
        } else {
            failures.insert(sticker)
        }
        return loaded
    }

    private func syncedScope() -> LibraryScope? {
        let current = scopeProvider()
        if current != scope {
            if current?.accountRef == scope?.accountRef { endLoads() } else { clear() }
            scope = current
        }
        return current
    }
}

/// The account's sticker packs as the picker and timeline need them.
@Observable
@MainActor
final class StickerLibrary: InstalledLibrary<[StickerPackFfi]> {
    typealias Packs = @MainActor (_ accountRef: String, _ installedOnly: Bool, _ search: String?) async throws -> [StickerPackFfi]
    typealias Sync = @MainActor (_ accountRef: String) async throws -> Void
    typealias PackAction = @MainActor (_ accountRef: String, _ input: String) async throws -> StickerPackFfi
    typealias Uninstall = @MainActor (_ accountRef: String, _ input: String) async throws -> Void
    typealias ShareLink = @MainActor (_ accountRef: String, _ coordinate: String) async throws -> String

    var installed: [StickerPackFfi] { contents }
    private(set) var isInstallingDefaults = false

    @ObservationIgnored private let packs: Packs
    @ObservationIgnored private let fetchPack: PackAction
    @ObservationIgnored private let install: PackAction
    @ObservationIgnored private let uninstall: Uninstall
    @ObservationIgnored private let shareLink: ShareLink
    @ObservationIgnored private let defaultPackLedger: StickerDefaultPackLedger
    @ObservationIgnored private var installingDefaults: (scope: LibraryScope, task: Task<Void, Never>)?

    init(scopeProvider: @escaping @MainActor () -> LibraryScope?, packs: @escaping Packs, sync: @escaping Sync,
         fetchPack: @escaping PackAction, install: @escaping PackAction, uninstall: @escaping Uninstall,
         shareLink: @escaping ShareLink, defaultPackLedger: StickerDefaultPackLedger = StickerDefaultPackLedger()) {
        self.packs = packs
        self.fetchPack = fetchPack
        self.install = install
        self.uninstall = uninstall
        self.shareLink = shareLink
        self.defaultPackLedger = defaultPackLedger
        super.init(scopeProvider: scopeProvider, empty: [], coordinates: { $0.map(\.coordinate) },
                   read: { try await packs($0, true, nil) }, refresh: sync)
    }

    /// Installs White Noise's default packs the account hasn't had yet. Waits
    /// for a successful `sync` of this account and runtime, so packs already
    /// on its relay list count as installed. A pack that fails to install
    /// (offline, say) is tried again next time; one that installed is
    /// recorded and never reinstalled.
    func installDefaultPacksIfNeeded() async {
        guard let scope = currentScope(), syncedScope == scope else { return }
        if let running = installingDefaults, running.scope == scope { return await running.task.value }
        await loadInstalledIfNeeded()
        guard currentScope() == scope, hasLoadedInstalled else { return }
        let ledger = defaultPackLedger
        let alreadyInstalled = Set(StickerDefaultPacks.coordinates).intersection(installedCoordinates)
        ledger.record(alreadyInstalled, accountRef: scope.accountRef)
        let pending = StickerDefaultPacks.toInstall(
            installed: installedCoordinates, offered: ledger.offered(accountRef: scope.accountRef))
        guard !pending.isEmpty else { return }

        let task = Task { [weak self, install] in
            for coordinate in pending {
                // An account switch or runtime restart cancels the rest.
                guard !Task.isCancelled, self?.scopeProvider() == scope else { return }
                // Removed by the person while earlier installs ran.
                guard !ledger.offered(accountRef: scope.accountRef).contains(coordinate) else { continue }
                let input = StickerDefaultPacks.installInput(for: coordinate)
                guard (try? await install(scope.accountRef, input)) != nil else { continue }
                ledger.record([coordinate], accountRef: scope.accountRef)
            }
        }
        installingDefaults = (scope, task)
        isInstallingDefaults = true
        await task.value
        if installingDefaults?.task == task {
            installingDefaults = nil
            isInstallingDefaults = false
        }
        guard currentScope() == scope else { return }
        await reloadInstalled()
    }

    func discover(search: String?) async throws -> [StickerPackFfi] {
        let query = search?.trimmingCharacters(in: .whitespacesAndNewlines)
        let found = try await inScope { try await packs($0, false, query?.isEmpty == false ? query : nil) }
        return StickerPackPresentation.discoverable(found, installed: installedCoordinates)
    }

    func lookUp(_ input: String) async throws -> StickerPackFfi {
        try await inScope { try await fetchPack($0, input) }
    }

    func install(_ pack: StickerPackFfi) async throws {
        guard let scope = currentScope() else { throw CancellationError() }
        _ = try await install(scope.accountRef, pack.coordinate)
        guard currentScope() == scope else { return }
        await reloadInstalled()
    }

    func uninstall(_ pack: StickerPackFfi) async throws {
        guard let scope = currentScope() else { throw CancellationError() }
        try await uninstall(scope.accountRef, pack.coordinate)
        // A default removed before it was recorded must not be installed again.
        if StickerDefaultPacks.coordinates.contains(pack.coordinate) {
            defaultPackLedger.record([pack.coordinate], accountRef: scope.accountRef)
        }
        guard currentScope() == scope else { return }
        await reloadInstalled()
    }

    /// MDK's Sonar link for `pack`, built offline with up to eight safe relay hints.
    func shareURL(for pack: StickerPackFfi) async throws -> URL {
        let link = try await inScope { try await shareLink($0, pack.coordinate) }
        guard let url = URL(string: link) else { throw URLError(.badURL) }
        return url
    }

    override func scopeDidChange() {
        installingDefaults?.task.cancel()
        installingDefaults = nil
        isInstallingDefaults = false
    }
}
