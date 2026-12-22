import ImageIO
import MarmotKit
import OSLog
import SwiftUI
import UIKit
import UniformTypeIdentifiers

nonisolated private enum GiphyPlaybackDiagnostics {
    static let log = Logger(
        subsystem: "dev.ipf.whitenoise.ios",
        category: "giphy-playback"
    )
}

@MainActor
@Observable
final class RemoteGIFLoadingStore {
    // Avoid the task-local isolated-deinit crash on iOS 26.2 and older.
    // https://github.com/swiftlang/swift/issues/88036
    nonisolated deinit {}

    static let shared = RemoteGIFLoadingStore()
    static let storageKey = "media.automaticallyLoadRemoteGIFs"
    static let scopeStorageKey = "media.remoteGIFScope"

    private let defaults: UserDefaults
    private let lockdownMode: LockdownModeStore
    @ObservationIgnored private let onChange: @MainActor () -> Void
    private(set) var storedScope: MediaAutoLoadScope?

    var scope: MediaAutoLoadScope { storedScope ?? lockdownMode.defaultScope }
    var hasCustomScope: Bool { storedScope != nil }
    var automaticallyLoads: Bool { scope != .off }

    init(
        defaults: UserDefaults = .standard,
        lockdownMode: LockdownModeStore? = nil,
        onChange: @escaping @MainActor () -> Void = { AttachmentPolicyBridge.shared.policyDidChange() }
    ) {
        self.defaults = defaults
        self.lockdownMode = lockdownMode ?? .shared
        self.onChange = onChange
        if let raw = defaults.string(forKey: Self.scopeStorageKey),
           let parsed = MediaAutoLoadScope(rawValue: raw) {
            self.storedScope = parsed
        } else if defaults.object(forKey: Self.storageKey) != nil {
            self.storedScope = defaults.bool(forKey: Self.storageKey) ? .acceptedChats : .off
        } else {
            self.storedScope = nil
        }
    }

    func loadsAutomatically(
        forSender senderAccountIdHex: String?,
        isFromMe: Bool,
        viewerAccountKey: String?,
        viewerAccountIdHex: String? = nil
    ) -> Bool {
        lockdownMode.allowsSender(
            scope: scope,
            senderAccountIdHex: senderAccountIdHex,
            isFromMe: isFromMe,
            viewerAccountKey: viewerAccountKey,
            viewerAccountIdHex: viewerAccountIdHex
        )
    }

    func setScope(_ scope: MediaAutoLoadScope) {
        guard storedScope != scope else { return }
        let previous = self.scope
        storedScope = scope
        HostSettingsSaveTiming.measure {
            defaults.set(scope.rawValue, forKey: Self.scopeStorageKey)
            defaults.removeObject(forKey: Self.storageKey)
        }
        if scope == .contacts || previous == .contacts {
            onChange()
        }
    }

    func setAutomaticallyLoads(_ enabled: Bool) {
        setScope(enabled ? .acceptedChats : .off)
    }

    func resetToDefault() {
        let previous = scope
        storedScope = nil
        HostSettingsSaveTiming.measure {
            defaults.removeObject(forKey: Self.scopeStorageKey)
            defaults.removeObject(forKey: Self.storageKey)
        }
        if previous == .contacts {
            onChange()
        }
    }
}

@MainActor
final class GiphyPlaybackBudget {
    static let shared = GiphyPlaybackBudget(maximumConcurrentPlaybacks: 6)

    let maximumConcurrentPlaybacks: Int
    private var reservations: Set<UUID> = []
    private var waiterOrder: [UUID] = []
    private var waiters: [UUID: CheckedContinuation<UUID?, Never>] = [:]

    init(maximumConcurrentPlaybacks: Int) {
        self.maximumConcurrentPlaybacks = max(1, maximumConcurrentPlaybacks)
    }

    var activePlaybackCount: Int {
        reservations.count
    }

    func acquire() async -> UUID? {
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                } else if reservations.count < maximumConcurrentPlaybacks {
                    let reservation = UUID()
                    reservations.insert(reservation)
                    continuation.resume(returning: reservation)
                } else {
                    waiterOrder.append(waiterID)
                    waiters[waiterID] = continuation
                }
            }
        } onCancel: {
            Task { @MainActor in
                self.cancelWaiter(waiterID)
            }
        }
    }

    func release(_ reservation: UUID) {
        guard reservations.remove(reservation) != nil else { return }
        resumeNextWaiter()
    }

    private func cancelWaiter(_ waiterID: UUID) {
        guard let continuation = waiters.removeValue(forKey: waiterID) else { return }
        waiterOrder.removeAll { $0 == waiterID }
        continuation.resume(returning: nil)
    }

    private func resumeNextWaiter() {
        while !waiterOrder.isEmpty {
            let waiterID = waiterOrder.removeFirst()
            guard let continuation = waiters.removeValue(forKey: waiterID) else { continue }
            let reservation = UUID()
            reservations.insert(reservation)
            continuation.resume(returning: reservation)
            return
        }
    }
}

nonisolated enum GiphyRemoteMediaLoader {
    typealias Fetch = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    struct PreparedPlayback: Sendable {
        let data: Data
        let aspectRatio: CGFloat?
    }

    static func preparePlayback(
        for media: RemoteGiphyMedia,
        apiKey: String? = GiphyBuildConfig.current().apiKey,
        fetch: @escaping Fetch = { try await RemoteImageFetch.data(for: $0) }
    ) async throws -> PreparedPlayback {
        guard RemoteGiphyMedia.validatedMediaURL(media.url.absoluteString) != nil else {
            throw Failure.invalidURL
        }

        let animatedMedia: RemoteGiphyMedia
        if media.url.pathExtension.lowercased() == "gif" {
            animatedMedia = media
        } else {
            guard let apiKey else {
                GiphyPlaybackDiagnostics.log.error("legacy_lookup_failed reason=missing_api_key")
                throw Failure.unsupportedMedia
            }
            do {
                var client = GiphySearchClient(apiKey: apiKey)
                client.fetch = fetch
                animatedMedia = try await client.resolveAnimatedMedia(for: media.url)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                GiphyPlaybackDiagnostics.log.error(
                    "legacy_lookup_failed error_type=\(String(reflecting: type(of: error)), privacy: .public)"
                )
                throw error
            }
        }

        return try await prepareAnimatedImage(
            url: animatedMedia.url,
            fallbackAspectRatio: animatedMedia.aspectRatio,
            fetch: fetch
        )
    }

    private static func prepareAnimatedImage(
        url: URL,
        fallbackAspectRatio: CGFloat,
        fetch: Fetch
    ) async throws -> PreparedPlayback {
        let data = try await downloadedData(
            for: url,
            accept: "image/gif",
            allowedMIMETypes: ["image/gif", "application/octet-stream"],
            fetch: fetch
        )
        let aspectRatio = try await Task.detached(priority: .utility) {
            try animatedImageAspectRatio(from: data)
        }.value
        return PreparedPlayback(
            data: data,
            aspectRatio: aspectRatio.isFinite && aspectRatio > 0 ? aspectRatio : fallbackAspectRatio
        )
    }

    static func animatedImageAspectRatio(from data: Data) throws -> CGFloat {
        guard let admitted = GIFPlaybackAdmission.inspect(data) else {
            throw Failure.unsupportedMedia
        }
        let options = AllowedImageFormat.sourceOptions(hint: .gif) as CFDictionary
        guard let source = CGImageSourceCreateWithData(data as CFData, options),
              CGImageSourceGetCount(source) == admitted.frameCount,
              CGImageSourceGetStatus(source) == .statusComplete,
              let type = CGImageSourceGetType(source),
              AllowedImageFormat.matches(detectedType: type, expected: .gif)
        else {
            GiphyPlaybackDiagnostics.log.error("image_decode_failed bytes=\(data.count, privacy: .public)")
            throw Failure.unsupportedMedia
        }
        return CGFloat(admitted.width) / CGFloat(admitted.height)
    }

    private static func downloadedData(
        for url: URL,
        accept: String,
        allowedMIMETypes: Set<String>,
        fetch: Fetch
    ) async throws -> Data {
        let request = RemoteImageFetch.request(for: url, accept: accept)
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await fetch(request)
        } catch {
            GiphyPlaybackDiagnostics.log.error(
                "media_transport_failed error_type=\(String(reflecting: type(of: error)), privacy: .public)"
            )
            throw error
        }
        guard let http = response as? HTTPURLResponse else {
            GiphyPlaybackDiagnostics.log.error("media_download_failed reason=non_http")
            throw Failure.invalidResponse
        }
        guard http.statusCode == 200 else {
            throw http.statusCode == 404 || http.statusCode == 410 ? Failure.unsupportedMedia : Failure.invalidResponse
        }
        guard !data.isEmpty,
              data.count <= GiphySearchClient.maximumMediaBytes,
              let mimeType = response.mimeType?.lowercased(),
              allowedMIMETypes.contains(mimeType)
        else {
            GiphyPlaybackDiagnostics.log.error(
                "media_download_failed status=\(http.statusCode, privacy: .public) bytes=\(data.count, privacy: .public) mime=\(response.mimeType ?? "none", privacy: .public)"
            )
            throw Failure.unsupportedMedia
        }
        return data
    }

    enum Failure: LocalizedError, Equatable {
        case invalidURL
        case invalidResponse
        case unsupportedMedia

        var errorDescription: String? {
            L10n.string("This GIF couldn't be loaded.")
        }
    }
}

nonisolated enum GiphyPlaybackLoadState: Equatable {
    case loading
    case playable
    case retryableFailure
    case unavailable

    var canSelect: Bool { self == .playable }

    var afterPreviewStops: Self {
        self == .playable || self == .retryableFailure ? .loading : self
    }

    static func failed(with error: Error) -> Self {
        if let failure = error as? GiphyRemoteMediaLoader.Failure,
           failure == .invalidURL || failure == .unsupportedMedia {
            return .unavailable
        }
        if (error as? URLError)?.code == .dataLengthExceedsMaximum
            || (error as? HostResolutionGuard.GuardError) == .resolvesToPrivateAddress {
            return .unavailable
        }
        if (error as? GiphySearchError) == .unsupportedMedia { return .unavailable }
        if let failure = error as? PinnedHTTPSFetcher.FetchError {
            switch failure {
            case .httpStatus(404), .httpStatus(410), .invalidRequest, .responseHeadersTooLarge,
                 .malformedResponse, .tooManyRedirects:
                return .unavailable
            case .httpStatus:
                break
            }
        }
        return .retryableFailure
    }
}

@MainActor
private final class GiphyPlaybackSession {
    let id = UUID()
    let aspectRatio: CGFloat
    let animatedImageData: Data
    private let playbackBudget: GiphyPlaybackBudget
    private let budgetReservation: UUID
    private var isStopped = false

    init(
        prepared: GiphyRemoteMediaLoader.PreparedPlayback,
        fallbackAspectRatio: CGFloat,
        playbackBudget: GiphyPlaybackBudget,
        budgetReservation: UUID
    ) {
        self.aspectRatio = prepared.aspectRatio ?? fallbackAspectRatio
        self.playbackBudget = playbackBudget
        self.budgetReservation = budgetReservation
        self.animatedImageData = prepared.data
    }

    func stop() {
        guard !isStopped else { return }
        isStopped = true
        playbackBudget.release(budgetReservation)
    }

    isolated deinit {
        stop()
    }
}

private struct GiphyPlaybackTaskID: Equatable {
    let contentID: String
    let isEligible: Bool
    let requestGeneration: UInt64
}

/// Keeps a timeline row's measured size independent of whether its playback
/// resource is currently resident. Visibility-driven playback teardown must
/// not revert the row to a different fallback height and feed that geometry
/// change back into the visibility calculation.
nonisolated struct StableGiphyDisplayGeometry: Equatable, Sendable {
    private(set) var aspectRatio: CGFloat

    init(fallbackAspectRatio: CGFloat) {
        aspectRatio = fallbackAspectRatio
    }

    mutating func record(decodedAspectRatio: CGFloat?) {
        guard let decodedAspectRatio,
              decodedAspectRatio.isFinite,
              decodedAspectRatio > 0
        else { return }
        aspectRatio = decodedAspectRatio
    }
}

final class GiphyAnimatedImageUIView: UIImageView {
    enum LoopMode { case forever, source }
    enum PlaybackEnd { case finished, failed }

    private var playbackID: UUID?
    private var playbackGeneration: UInt64 = 0
    private var retainedData: Data?

    override init(frame: CGRect) {
        super.init(frame: frame)
        contentMode = .scaleAspectFill
        clipsToBounds = true
        isUserInteractionEnabled = false
        setContentHuggingPriority(.defaultLow, for: .horizontal)
        setContentHuggingPriority(.defaultLow, for: .vertical)
        setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    }

    override var intrinsicContentSize: CGSize {
        CGSize(width: UIView.noIntrinsicMetric, height: UIView.noIntrinsicMetric)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    nonisolated static func sourceLoopCount(for source: CGImageSource) -> Int {
        let properties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any]
        let gif = properties?[kCGImagePropertyGIFDictionary] as? [CFString: Any]
        if let loops = gif?[kCGImagePropertyGIFLoopCount] as? Int {
            return loops
        }
        let webp = properties?[kCGImagePropertyWebPDictionary] as? [CFString: Any]
        if let loops = webp?[kCGImagePropertyWebPLoopCount] as? Int {
            return loops
        }
        return 1
    }

    nonisolated static func remainingFrames(for source: CGImageSource, frameCount: Int? = nil) -> Int? {
        let loops = sourceLoopCount(for: source)
        guard loops > 0 else { return nil }
        let count = frameCount ?? CGImageSourceGetCount(source)
        let total = count.multipliedReportingOverflow(by: loops)
        return total.overflow ? nil : total.partialValue
    }

    func play(
        data: Data,
        id: UUID,
        loopMode: LoopMode = .forever,
        precomputedRemainingFrames: Int?? = nil,
        onCompletion: ((PlaybackEnd) -> Void)? = nil
    ) {
        guard playbackID != id else { return }
        stop()
        playbackID = id
        retainedData = data
        playbackGeneration &+= 1
        let generation = playbackGeneration
        let options = loopMode == .forever ? [kCGImageAnimationLoopCount: Double.infinity] as CFDictionary : nil
        var remainingFrames: Int?
        if loopMode == .source, let precomputed = precomputedRemainingFrames {
            remainingFrames = precomputed
        } else if loopMode == .source,
                  let hint = AllowedImageFormat.sniff(data),
                  let source = CGImageSourceCreateWithData(
                      data as CFData,
                      AllowedImageFormat.sourceOptions(hint: hint) as CFDictionary
                  ),
                  AllowedImageFormat.matches(detectedType: CGImageSourceGetType(source), expected: hint) {
            remainingFrames = Self.remainingFrames(for: source)
        }
        let status = CGAnimateImageDataWithBlock(data as CFData, options) { [weak self] _, image, stop in
            guard let self,
                  self.playbackGeneration == generation
            else {
                stop.pointee = true
                return
            }
            self.image = UIImage(cgImage: image)
            if let remaining = remainingFrames, remaining > 0 {
                remainingFrames = remaining - 1
                if remaining == 1 {
                    stop.pointee = true
                    onCompletion?(.finished)
                }
            }
        }
        if status != noErr {
            GiphyPlaybackDiagnostics.log.error("animation_start_failed status=\(status, privacy: .public)")
            stop()
            if let onCompletion {
                Task { @MainActor in onCompletion(.failed) }
            }
        }
    }

    func stop() {
        playbackGeneration &+= 1
        playbackID = nil
        retainedData = nil
        image = nil
    }
}

private struct GiphyAnimatedImageView: UIViewRepresentable {
    let data: Data
    let playbackID: UUID

    func makeUIView(context: Context) -> GiphyAnimatedImageUIView {
        let view = GiphyAnimatedImageUIView(frame: .zero)
        view.play(data: data, id: playbackID)
        return view
    }

    func updateUIView(_ uiView: GiphyAnimatedImageUIView, context: Context) {
        uiView.play(data: data, id: playbackID)
    }

    func sizeThatFits(
        _ proposal: ProposedViewSize,
        uiView: GiphyAnimatedImageUIView,
        context: Context
    ) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ uiView: GiphyAnimatedImageUIView, coordinator: Void) {
        uiView.stop()
    }
}

private struct GiphyPlaybackView: View {
    let playback: GiphyPlaybackSession

    var body: some View {
        GiphyAnimatedImageView(data: playback.animatedImageData, playbackID: playback.id)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .clipped()
    }
}

nonisolated enum GiphySearchPreviewPolicy {
    static func allowsAutomaticLoad(lockdownModeEnabled: Bool, loadRequested: Bool) -> Bool {
        !lockdownModeEnabled || loadRequested
    }

    /// A search tile stays interactive when Lockdown Mode requires an explicit
    /// tap to load its preview, or once the preview has finished loading.
    static func isTileEnabled(
        lockdownModeEnabled: Bool,
        loadRequested: Bool,
        loadState: GiphyPlaybackLoadState
    ) -> Bool {
        !allowsAutomaticLoad(lockdownModeEnabled: lockdownModeEnabled, loadRequested: loadRequested)
            || loadState.canSelect
    }
}

nonisolated enum RemoteGiphyPlaybackTransition {
    static func shouldStop(isVisible: Bool, shouldLoad: Bool) -> Bool {
        !isVisible || !shouldLoad
    }
}

struct GiphySearchPreviewView: View {
    let media: RemoteGiphyMedia
    @Binding var loadState: GiphyPlaybackLoadState
    var loadRequested: Bool = false

    private let playbackBudget = GiphyPlaybackBudget.shared
    @State private var remoteGIFStore = RemoteGIFLoadingStore.shared
    @State private var playback: GiphyPlaybackSession?

    private var requiresExplicitLoad: Bool {
        remoteGIFStore.scope == .off
    }

    private var canLoadPreview: Bool {
        GiphySearchPreviewPolicy.allowsAutomaticLoad(
            lockdownModeEnabled: requiresExplicitLoad,
            loadRequested: loadRequested
        )
    }

    var body: some View {
        ZStack {
            Color(.tertiarySystemFill)
            if let playback {
                GiphyPlaybackView(playback: playback)
            } else if !canLoadPreview {
                VStack(spacing: 6) {
                    Image(systemName: "play.fill")
                        .font(.callout)
                    Text(L10n.string("Load Preview"))
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(.secondary)
                .padding(8)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if loadState == .unavailable || loadState == .retryableFailure {
                VStack(spacing: 6) {
                    Image(systemName: "photo")
                    Text(loadState == .unavailable
                        ? L10n.string("This GIF isn't supported.")
                        : L10n.string("This GIF couldn't be loaded."))
                        .font(.caption)
                        .multilineTextAlignment(.center)
                }
                .foregroundStyle(.secondary)
                .padding(8)
            } else {
                ProgressView()
                    .controlSize(.small)
            }
        }
        .task(id: "\(media.url.absoluteString):\(canLoadPreview)") {
            guard canLoadPreview else {
                stopPlayback()
                return
            }
            guard playback == nil, loadState == .loading,
                  let reservation = await playbackBudget.acquire()
            else { return }
            do {
                let prepared = try await GiphyRemoteMediaLoader.preparePlayback(for: media)
                guard !Task.isCancelled else {
                    playbackBudget.release(reservation)
                    return
                }
                playback = GiphyPlaybackSession(
                    prepared: prepared,
                    fallbackAspectRatio: media.aspectRatio,
                    playbackBudget: playbackBudget,
                    budgetReservation: reservation
                )
                loadState = .playable
            } catch is CancellationError {
                playbackBudget.release(reservation)
                return
            } catch {
                playbackBudget.release(reservation)
                loadState = .failed(with: error)
            }
        }
        .onChange(of: requiresExplicitLoad) { _, restricted in
            if restricted {
                stopPlayback()
            }
        }
        .onDisappear { stopPlayback() }
    }

    private func stopPlayback() {
        playback?.stop()
        playback = nil
        loadState = loadState.afterPreviewStops
    }
}

extension RemoteGiphyMedia {
    var displayedCredit: String {
        attribution.map { L10n.formatted("via GIPHY · %@", $0) } ?? L10n.string("via GIPHY")
    }
}

struct RemoteGiphyMediaView: View {
    let media: RemoteGiphyMedia
    let mayLoadAutomatically: Bool

    @State private var loadingStore = RemoteGIFLoadingStore.shared
    private let playbackBudget = GiphyPlaybackBudget.shared
    @State private var loadRequested = false
    @State private var loadRequestGeneration: UInt64 = 0
    @State private var isLoading = false
    @State private var failureState: GiphyPlaybackLoadState?
    @State private var playback: GiphyPlaybackSession?
    @State private var displayGeometry: StableGiphyDisplayGeometry
    @Environment(AppState.self) private var appState: AppState?
    @Environment(\.mediaSenderAccountIdHex) private var mediaSenderAccountIdHex
    @Environment(\.timelineRowVisibility) private var rowVisibility
    private var isTimelineRowVisible: Bool { rowVisibility?.isVisible ?? true }
    @Environment(\.allowsAutomaticMediaLoads) private var allowsAutomaticMediaLoads

    init(media: RemoteGiphyMedia, mayLoadAutomatically: Bool) {
        self.media = media
        self.mayLoadAutomatically = mayLoadAutomatically
        _displayGeometry = State(
            initialValue: StableGiphyDisplayGeometry(fallbackAspectRatio: media.aspectRatio)
        )
    }

    private var loadsAutomatically: Bool {
        allowsAutomaticMediaLoads
            && loadingStore.loadsAutomatically(
                forSender: mediaSenderAccountIdHex,
                isFromMe: mayLoadAutomatically,
                viewerAccountKey: appState?.activeAccountRef,
                viewerAccountIdHex: appState?.activeAccount?.accountIdHex
            )
    }

    private var shouldLoad: Bool {
        loadsAutomatically || loadRequested
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ZStack {
                Color.black
                if let playback {
                    GiphyPlaybackView(playback: playback)
                } else {
                    placeholder
                }
            }
            .aspectRatio(displayGeometry.aspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity)
            .clipped()

            HStack(spacing: 5) {
                TimelineSearchText(media.displayedCredit, keepsMatchVisible: true)
                    .lineLimit(1)
                Spacer(minLength: 4)
                if !loadsAutomatically && playback != nil {
                    Image(systemName: "hand.tap")
                        .accessibilityHidden(true)
                }
            }
            .font(.caption2)
            .foregroundStyle(.secondary)
            .padding(.horizontal, 9)
            .padding(.vertical, 7)
        }
        .background(Color(.secondarySystemBackground))
        .task(id: GiphyPlaybackTaskID(
            contentID: media.url.absoluteString,
            isEligible: isTimelineRowVisible && shouldLoad,
            requestGeneration: loadRequestGeneration
        )) {
            if RemoteGiphyPlaybackTransition.shouldStop(
                isVisible: isTimelineRowVisible,
                shouldLoad: shouldLoad
            ) {
                stopPlayback()
                return
            }
            guard playback == nil, failureState == nil else { return }
            await load()
        }
        .onDisappear { stopPlayback() }
        .onChange(of: isTimelineRowVisible) { _, isVisible in
            if !isVisible { stopPlayback() }
        }
        .onChange(of: loadingStore.scope) { _, nextScope in
            if nextScope == .off {
                loadRequested = false
                stopPlayback()
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(L10n.string("GIF via GIPHY"))
    }

    @ViewBuilder
    private var placeholder: some View {
        if isLoading {
            ProgressView()
                .tint(.white)
        } else if failureState == .unavailable {
            VStack(spacing: 10) {
                Image(systemName: "photo")
                    .font(.title2)
                Text(L10n.string("This GIF isn't supported."))
                    .font(.caption)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.white)
            .padding(12)
        } else {
            Button {
                failureState = nil
                loadRequested = true
                loadRequestGeneration &+= 1
            } label: {
                VStack(spacing: 10) {
                    Image(systemName: failureState != nil ? "arrow.clockwise" : "play.fill")
                        .font(.title2)
                        .foregroundStyle(.white)
                        .frame(width: 48, height: 48)
                        .background(.white.opacity(0.16), in: Circle())
                    Text(failureState != nil ? L10n.string("Retry") : L10n.string("Load GIF"))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                }
            }
            .buttonStyle(.plain)
        }
    }

    private func load() async {
        guard let reservation = await playbackBudget.acquire() else { return }
        guard !Task.isCancelled else {
            playbackBudget.release(reservation)
            return
        }
        isLoading = true
        failureState = nil
        defer { isLoading = false }
        do {
            let prepared = try await GiphyRemoteMediaLoader.preparePlayback(for: media)
            guard !Task.isCancelled else {
                playbackBudget.release(reservation)
                return
            }
            let session = GiphyPlaybackSession(
                prepared: prepared,
                fallbackAspectRatio: media.aspectRatio,
                playbackBudget: playbackBudget,
                budgetReservation: reservation
            )
            displayGeometry.record(decodedAspectRatio: session.aspectRatio)
            playback = session
        } catch is CancellationError {
            playbackBudget.release(reservation)
            return
        } catch {
            playbackBudget.release(reservation)
            failureState = .failed(with: error)
            loadRequested = false
        }
    }

    private func stopPlayback() {
        playback?.stop()
        playback = nil
    }
}
