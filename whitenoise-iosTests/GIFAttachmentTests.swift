import ImageIO
import MarmotKit
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import whitenoise_ios

@MainActor
struct GIFAttachmentTests {
    private let privateComment = "private-source-metadata"

    private func makeGIF() throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(data, UTType.gif.identifier as CFString, 2, nil))
        CGImageDestinationSetProperties(destination, [
            kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFLoopCount: 2],
        ] as CFDictionary)
        let context = try #require(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for (color, delay) in [(UIColor.red, 0.04), (UIColor.blue, 0.12)] {
            context.clear(CGRect(x: 0, y: 0, width: 4, height: 2))
            context.setFillColor(color.cgColor)
            context.fill(CGRect(x: 1, y: 0, width: 3, height: 2))
            let frame = try #require(context.makeImage())
            CGImageDestinationAddImage(destination, frame, [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: delay],
            ] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        var result = data as Data
        #expect(result.removeLast() == 0x3B)
        result.append(contentsOf: [0x21, 0xFE, UInt8(privateComment.utf8.count)])
        result.append(Data(privateComment.utf8))
        result.append(contentsOf: [0, 0x3B])
        return result
    }

    private func checkGIF(_ attachment: MediaDraftAttachment) throws {
        #expect(attachment.mediaType == "image/gif")
        #expect(attachment.isGIF)
        #expect(attachment.fileName.lowercased().hasSuffix(".gif"))
        #expect(attachment.dim == "4x2")
        #expect(attachment.thumbnail != nil)
        #expect(attachment.thumbhash != nil)
        #expect(attachment.data.range(of: Data(privateComment.utf8)) == nil)
        #expect(attachment.uploadRequest.plaintext == attachment.data)
        #expect(attachment.uploadRequest.mediaType == "image/gif")
        #expect(attachment.messageDraftAttachment.plaintext == attachment.data)
        let source = try #require(CGImageSourceCreateWithData(attachment.data as CFData, nil))
        #expect(CGImageSourceGetType(source) as String? == UTType.gif.identifier)
        #expect(CGImageSourceGetCount(source) == 2)
        let properties = try #require(CGImageSourceCopyProperties(source, nil) as? [CFString: Any])
        let gif = try #require(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
        #expect(gif[kCGImagePropertyGIFLoopCount] as? Int == 2)
        for (index, delay) in [0.04, 0.12].enumerated() {
            let properties = try #require(CGImageSourceCopyPropertiesAtIndex(source, index, nil) as? [CFString: Any])
            let gif = try #require(properties[kCGImagePropertyGIFDictionary] as? [CFString: Any])
            let actualDelay = try #require(gif[kCGImagePropertyGIFUnclampedDelayTime] as? Double)
            #expect(abs(actualDelay - delay) < 0.001)
            let image = try #require(CGImageSourceCreateImageAtIndex(source, index, nil))
            let pixels = try #require(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
                space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
            pixels.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 2))
            let bytes = try #require(pixels.data).assumingMemoryBound(to: UInt8.self)
            #expect(bytes[3] == 0, "GIF transparency survives preparation")
            #expect(bytes[4 + (index == 0 ? 0 : 2)] > 240, "Both distinct frames survive preparation")
        }
    }

    @Test(arguments: [UTType.gif.identifier, UTType.image.identifier, UTType.jpeg.identifier, nil])
    func preserveGIF(typeIdentifier: String?) async throws {
        let attachment = try await MediaDraftProcessor.preparedAttachment(
            from: makeGIF(), fileName: "animation.GIF", typeIdentifier: typeIdentifier)
        #expect(attachment.fileName == "animation.GIF")
        try checkGIF(attachment)
    }

    @Test func fileImportAndImageEntry() async throws {
        let data = try makeGIF()
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).gif")
        try data.write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }
        try checkGIF(await MediaDraftProcessor.preparedAttachment(fromFileURL: url))
        try checkGIF(MediaDraftProcessor.imageAttachment(from: data, fileName: nil))
        // Forwarding supplies no type hint and may have an incorrect filename.
        let forwarded = try await MediaDraftProcessor.preparedAttachment(from: data, fileName: "wrong.jpg")
        #expect(forwarded.fileName == "wrong.gif")
        try checkGIF(forwarded)
    }

    @Test(arguments: ["image/gif", "Image/GIF", " image/gif; charset=binary "])
    func recognizesGIF(mediaType: String) {
        let item = MessageMediaAttachment(id: "gif", reference: nil, fileName: "animation.gif",
            mediaType: mediaType, dim: nil, localData: nil)
        #expect(item.isGIF)
        let still = MessageMediaAttachment(id: "still", reference: nil, fileName: "photo.jpg",
            mediaType: "image/jpeg", dim: nil, localData: nil)
        #expect(!still.isGIF)
    }

    private func makeLongGIF(frameCount: Int) throws -> Data {
        let data = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(
            data, UTType.gif.identifier as CFString, frameCount, nil))
        let context = try #require(CGContext(data: nil, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        for index in 0..<frameCount {
            context.setFillColor(index.isMultiple(of: 2) ? UIColor.red.cgColor : UIColor.blue.cgColor)
            context.fill(CGRect(x: 0, y: 0, width: 1, height: 1))
            CGImageDestinationAddImage(destination, try #require(context.makeImage()), [
                kCGImagePropertyGIFDictionary: [kCGImagePropertyGIFDelayTime: 0.02],
            ] as CFDictionary)
        }
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func expectStill(_ attachment: MediaDraftAttachment) throws {
        #expect(attachment.mediaType == "image/jpeg")
        #expect(!attachment.isGIF)
        #expect(attachment.fileName.hasSuffix(".jpg"))
        #expect(try AttachmentGIF.source(from: attachment.data) == nil)
    }

    @Test func oversizedGIFSendsStill() async throws {
        var data = try makeGIF()
        data.append(Data(repeating: 0, count: MediaDraftProcessor.maxImageAttachmentBytes))
        try expectStill(MediaDraftProcessor.attachment(from: data, fileName: "large.gif"))
        try expectStill(MediaDraftProcessor.imageAttachment(from: data, fileName: "large.gif"))
        try expectStill(await MediaDraftProcessor.preparedAttachment(
            from: data, fileName: "large.gif", typeIdentifier: UTType.gif.identifier))
    }

    @Test func overlongGIFSendsStill() async throws {
        let data = try makeLongGIF(frameCount: 1001)
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.source(from: data)
        }
        try expectStill(MediaDraftProcessor.attachment(from: data, fileName: "long.gif"))
        try expectStill(MediaDraftProcessor.imageAttachment(from: data, fileName: "long.gif"))
        try expectStill(await MediaDraftProcessor.preparedAttachment(
            from: data, fileName: "long.gif", typeIdentifier: UTType.gif.identifier))
    }

    @Test func rejectsOversizedCanvas() throws {
        var data = try makeGIF()
        // GIF logical-screen dimensions are little-endian at offsets 6 and 8.
        data[6] = 0xFF
        data[7] = 0x7F
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.source(from: data)
        }
    }

    @Test func preserveDeltaFrames() throws {
        // Three optimized 2x2 subframes on a 4x2 canvas, at different offsets.
        let data = try #require(Data(base64Encoded:
            "R0lGODlhBAACAPEAAP8AAACAAAAA/wAAACH/C05FVFNDQVBFMi4wAwEBAAAh+QQEBAAAACwAAAAAAgACAAACAoRRACH5BAQEAAAALAIAAAACAAIAAAIClFUAIfkEBAQAAAAsAQAAAAIAAgAAAgKMUwA7"))
        let attachment = try MediaDraftProcessor.attachment(from: data, fileName: "delta.gif")
        #expect(attachment.dim == "4x2")
        let original = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let output = try #require(CGImageSourceCreateWithData(attachment.data as CFData, nil))
        #expect(CGImageSourceGetCount(output) == 3)
        for index in 0..<3 {
            let before = try #require(CGImageSourceCreateImageAtIndex(original, index, nil))
            let after = try #require(CGImageSourceCreateImageAtIndex(output, index, nil))
            #expect(try rgba(before) == rgba(after))
        }
        var excessive = data
        excessive[6] = 0
        excessive[7] = 16
        excessive[8] = 0
        excessive[9] = 16
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.source(from: excessive)
        }
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.source(from: Data(data.prefix(20)))
        }
    }

    private func rgba(_ image: CGImage) throws -> Data {
        let context = try #require(CGContext(data: nil, width: 4, height: 2, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        context.draw(image, in: CGRect(x: 0, y: 0, width: 4, height: 2))
        return Data(bytes: try #require(context.data), count: 32)
    }

    @Test func staticPhotoStaysJPEG() throws {
        let image = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 2)).image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 4, height: 2))
        }
        let data = try #require(image.pngData())
        let attachment = try MediaDraftProcessor.attachment(from: data, fileName: "photo.png")
        #expect(attachment.mediaType == "image/jpeg")
        #expect(attachment.fileName.hasSuffix(".jpg"))
        #expect(try AttachmentGIF.source(from: attachment.data) == nil)
    }

    // MARK: - Animated WebP

    private func makeStaticWebP() throws -> Data {
        try #require(Data(base64Encoded: "UklGRh4AAABXRUJQVlA4TBEAAAAvAAAAAAfQ//73v/+BiOh/AAA="))
    }

    private func makeAnimatedWebP(
        canvasWidth: Int = 1,
        canvasHeight: Int = 1,
        frameCount: Int = 2,
        loopCount: Int = 2
    ) throws -> Data {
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

        let staticWebP = try makeStaticWebP()
        let vp8lChunk = Array(staticWebP.dropFirst(12))
        let vp8x = chunk("VP8X", [0x12, 0x00, 0x00, 0x00] + le24(canvasWidth - 1) + le24(canvasHeight - 1))
        let anim = chunk("ANIM", [0x00, 0x00, 0x00, 0x00] + le16(loopCount))
        var body = Array("WEBP".utf8) + vp8x + anim
        for _ in 0..<frameCount {
            let anmfPayload = le24(0) + le24(0) + le24(0) + le24(0) + le24(80) + [0x00] + vp8lChunk
            body += chunk("ANMF", anmfPayload)
        }
        return Data(Array("RIFF".utf8) + le32(body.count) + body)
    }

    @Test func recognizesWebPSignature() throws {
        #expect(AttachmentGIF.hasWebPSignature(try makeStaticWebP()))
        #expect(AttachmentGIF.hasWebPSignature(try makeAnimatedWebP()))
        #expect(!AttachmentGIF.hasWebPSignature(try makeGIF()))
        #expect(!AttachmentGIF.hasWebPSignature(Data([0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x41, 0x56, 0x45])))
        #expect(!AttachmentGIF.hasWebPSignature(Data("RIFF".utf8)))
    }

    @Test(arguments: ["image/webp", "Image/WebP", " image/webp; charset=binary "])
    func recognizesWebPMediaType(mediaType: String) {
        let item = MessageMediaAttachment(id: "webp", reference: nil, fileName: "sticker.webp",
            mediaType: mediaType, dim: nil, localData: nil)
        #expect(item.isWebP)
        #expect(!item.isGIF)
        #expect(item.supportsAnimatedPlayback)
        #expect(item.isTranscriptGalleryMedia)

        let draft = MediaDraftAttachment(fileName: "sticker.webp", mediaType: mediaType, data: Data(), dim: nil)
        #expect(draft.isWebP)
        #expect(!draft.isGIF)
        #expect(draft.supportsAnimatedPlayback)

        let still = MessageMediaAttachment(id: "still", reference: nil, fileName: "photo.jpg",
            mediaType: "image/jpeg", dim: nil, localData: nil)
        #expect(!still.isWebP)
        #expect(!still.supportsAnimatedPlayback)
    }

    @Test func animatedSourceAcceptsAnimatedWebPAndKeepsStaticWebPAsSingleFrame() throws {
        let animated = try makeAnimatedWebP(frameCount: 2, loopCount: 3)
        let animatedSource = try #require(try AttachmentGIF.animatedSource(from: animated))
        #expect(CGImageSourceGetType(animatedSource) as String? == UTType.webP.identifier)
        #expect(CGImageSourceGetCount(animatedSource) == 2)
        #expect(GiphyAnimatedImageUIView.sourceLoopCount(for: animatedSource) == 3)

        let infinite = try makeAnimatedWebP(frameCount: 2, loopCount: 0)
        let infiniteSource = try #require(try AttachmentGIF.animatedSource(from: infinite))
        #expect(GiphyAnimatedImageUIView.sourceLoopCount(for: infiniteSource) == 0)

        let still = try makeStaticWebP()
        let stillSource = try #require(try AttachmentGIF.animatedSource(from: still))
        #expect(CGImageSourceGetCount(stillSource) == 1)
        #expect(GiphyAnimatedImageUIView.sourceLoopCount(for: stillSource) == 1)
    }

    @Test func animatedSourceRejectsUnsafeOrCorruptWebP() throws {
        let truncated = Data(try makeAnimatedWebP().prefix(20))
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.animatedSource(from: truncated)
        }

        let oversizedCanvas = try makeAnimatedWebP(canvasWidth: 5000, canvasHeight: 1, frameCount: 2)
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.animatedSource(from: oversizedCanvas)
        }

        let excessiveCanvasPixels = try makeAnimatedWebP(canvasWidth: 4096, canvasHeight: 4096, frameCount: 3)
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.animatedSource(from: excessiveCanvasPixels)
        }

        let overlong = try makeAnimatedWebP(frameCount: 1001)
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.animatedSource(from: overlong)
        }

        var oversizedBytes = try makeAnimatedWebP()
        oversizedBytes.append(Data(repeating: 0, count: MediaDraftProcessor.maxImageAttachmentBytes))
        #expect(throws: MediaDraftProcessor.Failure.self) {
            try AttachmentGIF.animatedSource(from: oversizedBytes)
        }
    }
}
