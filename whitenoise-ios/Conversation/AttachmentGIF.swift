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
        let remainingFrames: Int?
        private(set) var didFail = false
        @ObservationIgnored private var isStopped = false
        @ObservationIgnored private let budget: GiphyPlaybackBudget

        init(
            contentID: String,
            data: Data,
            id: UUID,
            remainingFrames: Int? = nil,
            budget: GiphyPlaybackBudget
        ) {
            self.contentID = contentID
            self.data = data
            self.id = id
            self.remainingFrames = remainingFrames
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

    private static func gifHeaderCanvas(_ data: Data) -> (width: Int, height: Int)? {
        let dimensions = Array(data.dropFirst(6).prefix(4))
        guard dimensions.count == 4 else { return nil }
        return (
            Int(dimensions[0]) | (Int(dimensions[1]) << 8),
            Int(dimensions[2]) | (Int(dimensions[3]) << 8)
        )
    }

    private static func webPVP8XCanvasSize(_ data: Data) -> (width: Int, height: Int)? {
        guard data.count >= 30,
              data.dropFirst(12).prefix(4) == Data("VP8X".utf8),
              let flags = data.dropFirst(20).first,
              (flags & 0x02) != 0 else { return nil }
        let bytes = Array(data.dropFirst(24).prefix(6))
        guard bytes.count == 6 else { return nil }
        let width = (Int(bytes[0]) | (Int(bytes[1]) << 8) | (Int(bytes[2]) << 16)) + 1
        let height = (Int(bytes[3]) | (Int(bytes[4]) << 8) | (Int(bytes[5]) << 16)) + 1
        return (width, height)
    }

    static func source(from data: Data) throws -> CGImageSource? {
        guard hasSignature(data) else { return nil }
        return try validatedSource(data, type: .gif, canvas: gifHeaderCanvas(data))
    }

    static func animatedSource(from data: Data) throws -> CGImageSource? {
        if hasSignature(data) {
            return try source(from: data)
        }
        // Only extended (VP8X) WebP can carry ANIM frames; simple WebP stays a still.
        guard hasWebPSignature(data), let canvas = webPVP8XCanvasSize(data) else { return nil }
        return try validatedSource(data, type: .webP, canvas: canvas)
    }

    private static func validatedSource(
        _ data: Data,
        type: UTType,
        canvas: (width: Int, height: Int)?
    ) throws -> CGImageSource {
        guard data.count <= MediaDraftProcessor.maxImageAttachmentBytes else {
            throw MediaDraftProcessor.Failure.attachmentTooLarge(data.count)
        }
        // The container header owns the canvas size; validate edge limits before
        // invoking ImageIO and enforce total pixel budget once frame count is known.
        guard let canvas,
              (1...Int(maxPixelEdge)).contains(canvas.width),
              (1...Int(maxPixelEdge)).contains(canvas.height)
        else { throw MediaDraftProcessor.Failure.unsupportedImage }
        guard let source = CGImageSourceCreateWithData(
            data as CFData,
            AllowedImageFormat.sourceOptions(hint: type) as CFDictionary
        ),
              CGImageSourceGetType(source) as String? == type.identifier
        else { throw MediaDraftProcessor.Failure.unsupportedImage }
        let count = CGImageSourceGetCount(source)
        guard (1...maxFrames).contains(count),
              CGImageSourceGetStatus(source) == .statusComplete,
              canvas.width * canvas.height <= maxTotalPixels / count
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
}

struct AttachmentGIFPlayback<Content: View>: View {
    let contentID: String
    let data: Data?
    let activity: AttachmentGIF.Activity
    @ViewBuilder let content: (AttachmentGIF.Playback?) -> Content

    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var lockdownMode = LockdownModeStore.shared
    @State private var playback: AttachmentGIF.Playback?

    private struct TaskID: Equatable {
        let contentID: String?
        let isEligible: Bool
    }

    private var taskID: TaskID {
        TaskID(contentID: data == nil ? nil : contentID,
            isEligible: activity == .active && scenePhase == .active && !reduceMotion && lockdownMode.attachmentScope != .off)
    }

    private struct PreparedAnimation: Sendable {
        let remainingFrames: Int?
    }

    var body: some View {
        content(taskID.isEligible && taskID.contentID != nil && playback?.contentID == contentID
            && playback?.didFail == false ? playback : nil)
            .task(id: taskID) {
                stop()
                guard taskID.isEligible, let data else { return }
                let prepared: PreparedAnimation? = await Task.detached(priority: .utility) {
                    guard let source = try? AttachmentGIF.animatedSource(from: data) else { return nil }
                    let frameCount = CGImageSourceGetCount(source)
                    guard frameCount > 1 else { return nil }
                    return PreparedAnimation(
                        remainingFrames: GiphyAnimatedImageUIView.remainingFrames(for: source, frameCount: frameCount)
                    )
                }.value
                guard let prepared, !Task.isCancelled, let id = await GiphyPlaybackBudget.shared.acquire() else { return }
                guard !Task.isCancelled else {
                    GiphyPlaybackBudget.shared.release(id)
                    return
                }
                playback = AttachmentGIF.Playback(
                    contentID: contentID,
                    data: data,
                    id: id,
                    remainingFrames: prepared.remainingFrames,
                    budget: .shared
                )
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
    var remainingFrames: Int?? = nil
    let onCompletion: (GiphyAnimatedImageUIView.PlaybackEnd) -> Void

    func makeUIView(context: Context) -> GiphyAnimatedImageUIView {
        GiphyAnimatedImageUIView(frame: .zero)
    }

    func updateUIView(_ view: GiphyAnimatedImageUIView, context: Context) {
        view.contentMode = contentMode
        view.play(
            data: data,
            id: playbackID,
            loopMode: .source,
            precomputedRemainingFrames: remainingFrames,
            onCompletion: onCompletion
        )
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: GiphyAnimatedImageUIView, context: Context) -> CGSize? {
        guard let width = proposal.width, let height = proposal.height else { return nil }
        return CGSize(width: width, height: height)
    }

    static func dismantleUIView(_ view: GiphyAnimatedImageUIView, coordinator: Void) {
        view.stop()
    }
}
