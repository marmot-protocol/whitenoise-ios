import ImageIO
import SwiftUI
import UniformTypeIdentifiers

nonisolated enum AttachmentGIF {
    enum Activity { case active, inactive }

    @MainActor
    @Observable
    final class Playback {
        let contentID: String
        let data: Data
        let id: UUID
        private(set) var didFail = false
        @ObservationIgnored private var isStopped = false
        @ObservationIgnored private let budget: GiphyPlaybackBudget

        init(contentID: String, data: Data, id: UUID, budget: GiphyPlaybackBudget) {
            self.contentID = contentID
            self.data = data
            self.id = id
            self.budget = budget
        }

        func stop() {
            guard !isStopped else { return }
            isStopped = true
            budget.release(id)
        }

        func finish(_ end: GiphyAnimatedImageUIView.PlaybackEnd) {
            if end == .failed { didFail = true }
            stop()
        }

        isolated deinit { stop() }
    }

    static let maxPixelEdge: CGFloat = 4096
    private static let maxFrames = 1000
    private static let maxTotalPixels = 32 * 1024 * 1024

    // Validate before either re-encoding local imports or playing peer-controlled bytes.
    static func hasSignature(_ data: Data) -> Bool {
        let signature = data.prefix(6)
        return signature == Data("GIF87a".utf8) || signature == Data("GIF89a".utf8)
    }

    static func hasWebPSignature(_ data: Data) -> Bool {
        guard data.count >= 12 else { return false }
        return data.prefix(4) == Data("RIFF".utf8) && data.dropFirst(8).prefix(4) == Data("WEBP".utf8)
    }

    /// Reads the VP8X extended-header canvas dimensions before invoking ImageIO
    /// so hostile headers fail fast without decoding or allocating.
    private static func webPVP8XCanvasSize(_ data: Data) -> (width: Int, height: Int)? {
        guard data.count >= 30, data.dropFirst(12).prefix(4) == Data("VP8X".utf8) else { return nil }
        let bytes = Array(data.dropFirst(24).prefix(6))
        guard bytes.count == 6 else { return nil }
        let width = (Int(bytes[0]) | (Int(bytes[1]) << 8) | (Int(bytes[2]) << 16)) + 1
        let height = (Int(bytes[3]) | (Int(bytes[4]) << 8) | (Int(bytes[5]) << 16)) + 1
        return (width, height)
    }

    static func source(from data: Data) throws -> CGImageSource? {
        guard hasSignature(data) else { return nil }
        guard data.count <= MediaDraftProcessor.maxImageAttachmentBytes else {
            throw MediaDraftProcessor.Failure.attachmentTooLarge(data.count)
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.gif.identifier
        else { throw MediaDraftProcessor.Failure.unsupportedImage }
        let count = CGImageSourceGetCount(source)
        guard (1...maxFrames).contains(count), CGImageSourceGetStatus(source) == .statusComplete else {
            throw MediaDraftProcessor.Failure.unsupportedImage
        }
        // The GIF header owns the canvas size; container properties may omit it.
        let dimensions = Array(data.dropFirst(6).prefix(4))
        guard dimensions.count == 4 else { throw MediaDraftProcessor.Failure.unsupportedImage }
        let width = Int(dimensions[0]) | (Int(dimensions[1]) << 8)
        let height = Int(dimensions[2]) | (Int(dimensions[3]) << 8)
        guard (1...Int(maxPixelEdge)).contains(width), (1...Int(maxPixelEdge)).contains(height),
              width * height <= maxTotalPixels / count
        else { throw MediaDraftProcessor.Failure.unsupportedImage }
        var remainingPixels = maxTotalPixels
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...Int(maxPixelEdge)).contains(width), (1...Int(maxPixelEdge)).contains(height),
                  width * height <= remainingPixels
            else { throw MediaDraftProcessor.Failure.unsupportedImage }
            remainingPixels -= width * height
        }
        return source
    }

    static func animatedSource(from data: Data) throws -> CGImageSource? {
        if hasSignature(data) {
            return try source(from: data)
        }
        guard hasWebPSignature(data) else { return nil }
        guard data.count <= MediaDraftProcessor.maxImageAttachmentBytes else {
            throw MediaDraftProcessor.Failure.attachmentTooLarge(data.count)
        }
        let vp8xCanvas = webPVP8XCanvasSize(data)
        if let canvas = vp8xCanvas {
            guard (1...Int(maxPixelEdge)).contains(canvas.width),
                  (1...Int(maxPixelEdge)).contains(canvas.height),
                  canvas.width * canvas.height <= maxTotalPixels
            else { throw MediaDraftProcessor.Failure.unsupportedImage }
        }
        guard let source = CGImageSourceCreateWithData(data as CFData, [kCGImageSourceShouldCache: false] as CFDictionary),
              CGImageSourceGetType(source) as String? == UTType.webP.identifier
        else { throw MediaDraftProcessor.Failure.unsupportedImage }
        let count = CGImageSourceGetCount(source)
        guard (1...maxFrames).contains(count), CGImageSourceGetStatus(source) == .statusComplete else {
            throw MediaDraftProcessor.Failure.unsupportedImage
        }
        if let canvas = vp8xCanvas {
            guard canvas.width * canvas.height <= maxTotalPixels / count else {
                throw MediaDraftProcessor.Failure.unsupportedImage
            }
        }
        if let containerProperties = CGImageSourceCopyProperties(source, nil) as? [CFString: Any],
           let webp = containerProperties[kCGImagePropertyWebPDictionary] as? [CFString: Any],
           let width = webp[kCGImagePropertyWebPCanvasPixelWidth] as? Int,
           let height = webp[kCGImagePropertyWebPCanvasPixelHeight] as? Int {
            guard (1...Int(maxPixelEdge)).contains(width), (1...Int(maxPixelEdge)).contains(height),
                  width * height <= maxTotalPixels / count
            else { throw MediaDraftProcessor.Failure.unsupportedImage }
        }
        var remainingPixels = maxTotalPixels
        for index in 0..<count {
            guard let properties = CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any],
                  let width = properties[kCGImagePropertyPixelWidth] as? Int,
                  let height = properties[kCGImagePropertyPixelHeight] as? Int,
                  (1...Int(maxPixelEdge)).contains(width), (1...Int(maxPixelEdge)).contains(height),
                  width * height <= remainingPixels
            else { throw MediaDraftProcessor.Failure.unsupportedImage }
            remainingPixels -= width * height
        }
        return source
    }
}

struct AttachmentGIFPlayback<Content: View>: View {
    let contentID: String
    let data: Data?
    let activity: AttachmentGIF.Activity
    @ViewBuilder let content: (AttachmentGIF.Playback?) -> Content

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var playback: AttachmentGIF.Playback?

    private struct TaskID: Equatable {
        let contentID: String?
        let isEligible: Bool
    }

    private var taskID: TaskID {
        TaskID(contentID: data == nil ? nil : contentID,
            isEligible: activity == .active && scenePhase == .active && !reduceMotion)
    }

    var body: some View {
        content(taskID.isEligible && taskID.contentID != nil && playback?.contentID == contentID
            && playback?.didFail == false ? playback : nil)
            .task(id: taskID) {
                stop()
                guard taskID.isEligible, let data else { return }
                let canPlay = await Task.detached(priority: .utility) {
                    guard let source = try? AttachmentGIF.animatedSource(from: data) else { return false }
                    return CGImageSourceGetCount(source) > 1
                }.value
                guard canPlay, !Task.isCancelled, let id = await GiphyPlaybackBudget.shared.acquire() else { return }
                guard !Task.isCancelled else {
                    GiphyPlaybackBudget.shared.release(id)
                    return
                }
                playback = AttachmentGIF.Playback(contentID: contentID, data: data, id: id, budget: .shared)
            }
            .onDisappear { stop() }
    }

    private func stop() {
        guard let playback else { return }
        playback.stop()
        self.playback = nil
    }
}

struct AttachmentGIFImage: UIViewRepresentable {
    let data: Data
    let playbackID: UUID
    let contentMode: UIView.ContentMode
    let onCompletion: (GiphyAnimatedImageUIView.PlaybackEnd) -> Void

    func makeUIView(context: Context) -> GiphyAnimatedImageUIView {
        GiphyAnimatedImageUIView(frame: .zero)
    }

    func updateUIView(_ view: GiphyAnimatedImageUIView, context: Context) {
        view.contentMode = contentMode
        view.play(data: data, id: playbackID, loopMode: .source, onCompletion: onCompletion)
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: GiphyAnimatedImageUIView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ view: GiphyAnimatedImageUIView, coordinator: Void) {
        view.stop()
    }
}
