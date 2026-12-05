import SwiftUI
import ImageIO
import Testing
import UniformTypeIdentifiers
import XCTest
@testable import whitenoise_ios

@MainActor
final class MediaImageZoomTests: XCTestCase {
    func testGIFPlaybackKeepsZoom() async throws {
        let data = try makeTwoFrameGIF()
        let view = makeViewer()
        let poster = try XCTUnwrap(view.imageView.image)
        let budget = GiphyPlaybackBudget(maximumConcurrentPlaybacks: 1)
        let reservation = await budget.acquire()
        let id = try XCTUnwrap(reservation)
        let playback = AttachmentGIF.Playback(contentID: "gif", data: data, id: id, budget: budget)
        defer { playback.stop() }
        let finished = expectation(description: "playback finished")
        var end: GiphyAnimatedImageUIView.PlaybackEnd?
        var completionFrame: UIImage?
        view.setZoomScale(2.5, animated: false)
        view.displayGIF(data: data, id: id) {
            end = $0
            completionFrame = view.imageView.image
            playback.finish($0)
            finished.fulfill()
        }
        defer { view.displayGIF(data: nil, id: nil) }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertEqual(end, .finished)
        let finalFrame = try XCTUnwrap(completionFrame)
        XCTAssertEqual(try redComponent(of: finalFrame), 0, "Completion lands on the last, blue frame")
        XCTAssertEqual(budget.activePlaybackCount, 0)
        XCTAssertFalse(playback.didFail)
        // A stopped animation produces no event, so this is a bounded negative
        // check: any later frame would replace the image within three frame
        // delays (0.1 s each) and fail the inverted expectation immediately.
        let laterFrame = expectation(description: "A frame after completion")
        laterFrame.isInverted = true
        let frameObservation = view.imageView.observe(\.image, options: [.new]) { @Sendable _, _ in
            laterFrame.fulfill()
        }
        await fulfillment(of: [laterFrame], timeout: 0.3)
        frameObservation.invalidate()
        XCTAssertTrue(view.imageView.image === finalFrame, "Finite-loop GIFs must stop at their last frame")
        view.display(poster)
        view.displayGIF(data: data, id: id)
        view.layoutIfNeeded()
        XCTAssertEqual(view.zoomScale, 2.5)
        view.displayGIF(data: nil, id: nil)
        XCTAssertTrue(view.imageView.image === poster, "Cancelling playback restores the still image")
    }

    func testFailedGIFStartRestoresStill() async throws {
        let view = makeViewer()
        let poster = try XCTUnwrap(view.imageView.image)
        let budget = GiphyPlaybackBudget(maximumConcurrentPlaybacks: 1)
        let reservation = await budget.acquire()
        let id = try XCTUnwrap(reservation)
        let playback = AttachmentGIF.Playback(contentID: "gif", data: Data(), id: id, budget: budget)
        let ended = expectation(description: "playback ended")
        var end: GiphyAnimatedImageUIView.PlaybackEnd?
        view.displayGIF(data: Data("GIF89a-not-an-animation".utf8), id: id) {
            end = $0
            playback.finish($0)
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(end, .failed)
        XCTAssertTrue(playback.didFail)
        XCTAssertEqual(budget.activePlaybackCount, 0)
        XCTAssertTrue(view.imageView.image === poster, "A failed start must fall back to the still image")
    }

    func testAnimatedWebPPlaybackKeepsZoom() async throws {
        let data = try makeTwoFrameAnimatedWebP(loopCount: 1)
        let view = makeViewer()
        let poster = try XCTUnwrap(view.imageView.image)
        let budget = GiphyPlaybackBudget(maximumConcurrentPlaybacks: 1)
        let reservation = await budget.acquire()
        let id = try XCTUnwrap(reservation)
        let playback = AttachmentGIF.Playback(contentID: "webp", data: data, id: id, budget: budget)
        defer { playback.stop() }
        let finished = expectation(description: "webp playback finished")
        var end: GiphyAnimatedImageUIView.PlaybackEnd?
        var completionFrame: UIImage?
        view.setZoomScale(2.5, animated: false)
        view.displayGIF(data: data, id: id) {
            end = $0
            completionFrame = view.imageView.image
            playback.finish($0)
            finished.fulfill()
        }
        defer { view.displayGIF(data: nil, id: nil) }
        await fulfillment(of: [finished], timeout: 10)
        XCTAssertEqual(end, .finished)
        let finalFrame = try XCTUnwrap(completionFrame)
        XCTAssertFalse(finalFrame === poster, "Playback must advance past the poster frame")
        XCTAssertEqual(budget.activePlaybackCount, 0)
        XCTAssertFalse(playback.didFail)
        let laterFrame = expectation(description: "A WebP frame after completion")
        laterFrame.isInverted = true
        let frameObservation = view.imageView.observe(\.image, options: [.new]) { @Sendable _, _ in
            laterFrame.fulfill()
        }
        await fulfillment(of: [laterFrame], timeout: 0.3)
        frameObservation.invalidate()
        XCTAssertTrue(view.imageView.image === finalFrame, "Finite-loop WebPs must stop at their last frame")
        view.display(poster)
        view.displayGIF(data: data, id: id)
        view.layoutIfNeeded()
        XCTAssertEqual(view.zoomScale, 2.5)
        view.displayGIF(data: nil, id: nil)
        XCTAssertTrue(view.imageView.image === poster, "Cancelling WebP playback restores the still image")
    }

    func testFailedWebPStartRestoresStill() async throws {
        let view = makeViewer()
        let poster = try XCTUnwrap(view.imageView.image)
        let budget = GiphyPlaybackBudget(maximumConcurrentPlaybacks: 1)
        let reservation = await budget.acquire()
        let id = try XCTUnwrap(reservation)
        let playback = AttachmentGIF.Playback(contentID: "webp-bad", data: Data(), id: id, budget: budget)
        let ended = expectation(description: "webp playback ended")
        var end: GiphyAnimatedImageUIView.PlaybackEnd?
        view.displayGIF(data: Data("RIFF0000WEBP-invalid".utf8), id: id) {
            end = $0
            playback.finish($0)
            ended.fulfill()
        }
        await fulfillment(of: [ended], timeout: 5)
        XCTAssertEqual(end, .failed)
        XCTAssertTrue(playback.didFail)
        XCTAssertEqual(budget.activePlaybackCount, 0)
        XCTAssertTrue(view.imageView.image === poster, "A failed WebP start must fall back to the still image")
    }

    private func makeTwoFrameAnimatedWebP(loopCount: Int) throws -> Data {
        func le16(_ value: Int) -> [UInt8] {
            [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF)]
        }
        func le24(_ value: Int) -> [UInt8] {
            [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF)]
        }
        func le32(_ value: Int) -> [UInt8] {
            [UInt8(value & 0xFF), UInt8((value >> 8) & 0xFF), UInt8((value >> 16) & 0xFF), UInt8((value >> 24) & 0xFF)]
        }
        func chunk(_ fourCC: String, _ payload: [UInt8]) -> [UInt8] {
            var bytes = Array(fourCC.utf8) + le32(payload.count) + payload
            if !payload.count.isMultiple(of: 2) { bytes.append(0) }
            return bytes
        }
        let staticWebP = try XCTUnwrap(Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA="))
        let vp8lChunk = Array(staticWebP.dropFirst(12))
        let vp8x = chunk("VP8X", [0x12, 0x00, 0x00, 0x00] + le24(0) + le24(0))
        let anim = chunk("ANIM", [0x00, 0x00, 0x00, 0x00] + le16(loopCount))
        var body = Array("WEBP".utf8) + vp8x + anim
        for _ in 0..<2 {
            let anmfPayload = le24(0) + le24(0) + le24(0) + le24(0) + le24(80) + [0x00] + vp8lChunk
            body += chunk("ANMF", anmfPayload)
        }
        return Data(Array("RIFF".utf8) + le32(body.count) + body)
    }

    private func makeTwoFrameGIF() throws -> Data {
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 1],
        ] as CFDictionary)
        let format = UIGraphicsImageRendererFormat.default()
        format.scale = 1
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 2), format: format)
        for color in [UIColor.red, .blue] {
            let image = renderer.image { context in
                color.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
            }
            CGImageDestinationAddImage(destination, try XCTUnwrap(image.cgImage), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.1],
            ] as CFDictionary)
        }
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func redComponent(of image: UIImage) throws -> UInt8 {
        let frame = try XCTUnwrap(image.cgImage)
        let context = try XCTUnwrap(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(frame, in: CGRect(x: 0, y: 0, width: 1, height: 1))
        return try XCTUnwrap(context.data).assumingMemoryBound(to: UInt8.self)[0]
    }

    private func makeViewer(size: CGSize = CGSize(width: 390, height: 844)) -> MediaImageScrollView {
        let view = MediaImageScrollView(frame: CGRect(origin: .zero, size: size))
        let image = UIGraphicsImageRenderer(size: CGSize(width: 800, height: 600)).image { context in
            UIColor.systemTeal.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 800, height: 600))
            UIColor.systemOrange.setFill()
            context.fill(CGRect(x: 200, y: 150, width: 400, height: 300))
            ("Zoom detail" as NSString).draw(at: CGPoint(x: 300, y: 280),
                withAttributes: [.font: UIFont.systemFont(ofSize: 32), .foregroundColor: UIColor.black])
        }
        view.display(image)
        view.layoutIfNeeded()
        return view
    }

    func testFitYieldsPansToGalleryAndDoubleTapEnablesPanning() {
        let view = makeViewer()
        XCTAssertEqual(view.imageView.frame.width, 390, accuracy: 0.1)
        XCTAssertEqual(view.imageView.center.y, 422, accuracy: 0.1)
        XCTAssertTrue(view.alwaysBounceHorizontal)
        XCTAssertTrue(view.alwaysBounceVertical)
        XCTAssertFalse(view.gestureRecognizerShouldBegin(view.panGestureRecognizer))
        view.toggleZoom(at: CGPoint(x: 195, y: 146.25), animated: false)
        XCTAssertEqual(view.zoomScale, 2.5, accuracy: 0.01)
        XCTAssertTrue(view.gestureRecognizerShouldBegin(view.panGestureRecognizer))
        view.toggleZoom(at: .zero, animated: false)
        XCTAssertEqual(view.zoomScale, 1)
        XCTAssertFalse(view.gestureRecognizerShouldBegin(view.panGestureRecognizer))
    }

    func testShrinkingViewportKeepsCenteredImageDetailWhenItBecomesScrollable() {
        let view = makeViewer(size: CGSize(width: 400, height: 800))
        view.preservesZoomOnHeightChange = true
        view.setZoomScale(2.5, animated: false)
        view.layoutIfNeeded()
        func viewedPoint() -> CGPoint {
            view.imageView.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), from: view)
        }
        let before = viewedPoint()
        view.frame.size.height = 600
        view.layoutIfNeeded()
        XCTAssertEqual(viewedPoint().y, before.y, accuracy: 0.5)
        XCTAssertEqual(view.zoomScale, 2.5)
    }

    func testOrdinaryUpdatesPreserveZoomAndRotationRefitsImage() {
        let view = makeViewer()
        view.setZoomScale(3, animated: false)
        view.display(view.imageView.image!)
        view.layoutIfNeeded()
        XCTAssertEqual(view.zoomScale, 3)
        view.frame.size = CGSize(width: 844, height: 390)
        view.layoutIfNeeded()
        XCTAssertEqual(view.zoomScale, 1)
        XCTAssertEqual(view.imageView.frame.height, 390, accuracy: 0.1)
        XCTAssertEqual(view.imageView.center.x, 422, accuracy: 0.1)
    }

    func testAccessibleZoomIsBoundedAndReturnsToFit() {
        let view = makeViewer()
        for _ in 0..<10 { view.accessibilityIncrement() }
        XCTAssertEqual(view.zoomScale, 5)
        for _ in 0..<10 { view.accessibilityDecrement() }
        XCTAssertFalse(view.isZoomed)
        XCTAssertTrue(view.accessibilityTraits.contains(.adjustable))
    }

    func testRenderedFitAndZoomOnPhoneAndTablet() {
        for size in [CGSize(width: 390, height: 844), CGSize(width: 1024, height: 768)] {
            let view = makeViewer(size: size)
            view.backgroundColor = .black
            let container = UIView(frame: view.frame)
            container.addSubview(view)
            for scale: CGFloat in [1, 2.5] {
                view.setZoomScale(scale, animated: false)
                view.layoutIfNeeded()
                let visibleFrame = container.convert(view.imageView.bounds, from: view.imageView)
                XCTAssertTrue(visibleFrame.contains(CGPoint(x: size.width / 2, y: size.height / 2)))
                let rendered = UIGraphicsImageRenderer(size: size).image { context in
                    container.layer.render(in: context.cgContext)
                }
                let attachment = XCTAttachment(image: rendered)
                attachment.name = "media-zoom-\(Int(size.width))-\(scale)"
                attachment.lifetime = .keepAlways
                add(attachment)
                XCTAssertEqual(rendered.size, size)
            }
        }
    }

    func testHostedGalleryOnlyLoadsSelectedImageAndKeepsZoomAcrossChromeUpdates() async throws {
        let image = makeViewer().imageView.image!
        let data = try XCTUnwrap(image.pngData())
        let items = ["selected", "neighbour"].map {
            MessageMediaAttachment(id: $0, reference: nil, fileName: "image.png",
                mediaType: "image/png", dim: nil, localData: nil)
        }
        let gallery = try XCTUnwrap(MessageMediaGallery(items: items, initialItem: items[0]))
        var requestedIDs = [String]()
        let loader = ConversationMediaLoader { item in
            requestedIDs.append(item.id)
            return data
        }
        let host = UIHostingController(rootView: MessageMediaFullscreenGalleryView(
            gallery: gallery, onLoadMedia: loader, onDismiss: {}).environment(AppState.test()))
        try await withHostedWindow(host, frame: CGRect(x: 0, y: 0, width: 390, height: 844)) { _ in
            // The page decodes off the MainActor at utility priority, which a
            // loaded CI runner can starve for seconds; wait for the hosted view.
            try await waitForHostedUpdate(host) { findZoomView(host.view) != nil }
            let zoom = try XCTUnwrap(findZoomView(host.view))
            XCTAssertFalse(requestedIDs.isEmpty)
            XCTAssertEqual(Set(requestedIDs), ["selected"])
            zoom.setZoomScale(2.5, animated: false)
            try await toggleChromeAndAwaitRepresentableUpdate(zoom, host: host)
            XCTAssertEqual(zoom.zoomScale, 2.5)
            XCTAssertEqual(Set(requestedIDs), ["selected"])
            try await toggleChromeAndAwaitRepresentableUpdate(zoom, host: host)
            XCTAssertEqual(zoom.zoomScale, 2.5)
            let rendered = UIGraphicsImageRenderer(size: host.view.bounds.size).image { _ in
                host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true)
            }
            let attachment = XCTAttachment(image: rendered)
            attachment.name = "hosted-fullscreen-gallery-zoomed"
            attachment.lifetime = .keepAlways
            add(attachment)
        }
    }

    /// `updateUIView` reassigns `onTap`, so clearing it after the tap proves
    /// the chrome change reached the representable before zoom is asserted.
    private func toggleChromeAndAwaitRepresentableUpdate(
        _ zoom: MediaImageScrollView,
        host: UIViewController
    ) async throws {
        let onTap = try XCTUnwrap(zoom.onTap)
        zoom.onTap = nil
        onTap()
        try await waitForHostedUpdate(host) { zoom.onTap != nil }
    }

    /// Runs the host's layout pass, which flushes pending SwiftUI updates,
    /// before each check of `condition`. The off-main decode has no completion
    /// the test can observe, so this is a bounded poll.
    private func waitForHostedUpdate(
        _ host: UIViewController,
        file: StaticString = #filePath,
        line: UInt = #line,
        until condition: () -> Bool
    ) async throws {
        do {
            try await eventually(timeout: .seconds(60)) {
                host.view.setNeedsLayout()
                host.view.layoutIfNeeded()
                return condition()
            }
        } catch {
            XCTFail("Hosted gallery did not reach the expected state: \(error)", file: file, line: line)
            throw error
        }
    }

    private func findZoomView(_ view: UIView) -> MediaImageScrollView? {
        if let zoom = view as? MediaImageScrollView { return zoom }
        return view.subviews.lazy.compactMap { self.findZoomView($0) }.first
    }
}
