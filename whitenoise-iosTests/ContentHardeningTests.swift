import Foundation
import ImageIO
import MarmotKit
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import whitenoise_ios

/// Regression coverage for #1517 (automatic ImageIO allowlist + MDK verified
/// kind + type hint) and #1520 (MDK display_name + bidi filename stripping +
/// shared IDN host detection).
struct ContentHardeningTests {
    private static func disallowedFormatSamples() -> [(name: String, data: Data)] {
        [
            ("tiff-le", Data([0x49, 0x49, 0x2A, 0x00, 0x08, 0x00, 0x00, 0x00])),
            ("tiff-be", Data([0x4D, 0x4D, 0x00, 0x2A, 0x00, 0x00, 0x00, 0x08])),
            ("psd", Data("8BPS\0\u{0001}\0\0\0\0\0\0".utf8)),
            ("openexr", Data([0x76, 0x2F, 0x31, 0x01, 0x02, 0x00, 0x00, 0x00])),
            ("bmp", Data("BM\u{0036}\0\0\0\0\0\0\0\u{0036}\0\0\0".utf8)),
            ("ico", Data([0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x10, 0x10])),
            ("icns", Data("icns\0\0\0\u{0010}icp4\0\0\0\u{0008}".utf8)),
            ("jp2", Data([0x00, 0x00, 0x00, 0x0C, 0x6A, 0x50, 0x20, 0x20, 0x0D, 0x0A, 0x87, 0x0A])),
            ("jxl-codestream", Data([0xFF, 0x0A, 0x00, 0x00, 0x00, 0x00])),
            ("jxl-container", Data([0x00, 0x00, 0x00, 0x0C, 0x66, 0x74, 0x79, 0x70, 0x6A, 0x78, 0x6C, 0x20])),
            ("svg", Data("<svg xmlns=\"http://www.w3.org/2000/svg\"><rect width=\"8\" height=\"8\"/></svg>".utf8)),
            ("pdf", Data("%PDF-1.7\n1 0 obj\n<<>>\nendobj\n".utf8)),
            ("avif-major", Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x61, 0x76, 0x69, 0x66, 0x00, 0x00, 0x00, 0x00, 0x6D, 0x69, 0x66, 0x31])),
            ("avif-compat", Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31, 0x00, 0x00, 0x00, 0x00, 0x61, 0x76, 0x69, 0x66])),
            ("heic-major", Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63])),
            ("heic-compat", Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31, 0x00, 0x00, 0x00, 0x00, 0x68, 0x65, 0x69, 0x63])),
            ("heif-compat", Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31, 0x00, 0x00, 0x00, 0x00, 0x68, 0x65, 0x69, 0x66])),
            ("mif1-only", Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31])),
            ("heic-with-avif", Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63, 0x00, 0x00, 0x00, 0x00, 0x61, 0x76, 0x69, 0x66])),
        ]
    }

    private static func validPNGData() throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let image = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        return try #require(image.pngData())
    }

    private static func validHEICData() -> Data? {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let image = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        guard let cgImage = image.cgImage else { return nil }
        let mutableData = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            mutableData,
            UTType.heic.identifier as CFString,
            1,
            nil
        ) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cgImage, nil)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return mutableData as Data
    }

    private static func validTIFFData() throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 8))
        let image = renderer.image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 8))
        }
        let cgImage = try #require(image.cgImage)
        let data = NSMutableData()
        let destination = try #require(
            CGImageDestinationCreateWithData(data, UTType.tiff.identifier as CFString, 1, nil)
        )
        CGImageDestinationAddImage(destination, cgImage, nil)
        #expect(CGImageDestinationFinalize(destination))
        return data as Data
    }

    // MARK: - #1517 Automatic ImageIO Allowlist & MDK Verified Kind

    @Test func magicByteSnifferRecognizesOnlyAllowlistedImageFormats() {
        #expect(AllowedImageFormat.sniff(Data([0xFF, 0xD8, 0xFF, 0xE0])) == .jpeg)
        #expect(AllowedImageFormat.sniff(Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) == .png)
        #expect(AllowedImageFormat.sniff(Data("GIF89a".utf8)) == .gif)
        #expect(AllowedImageFormat.sniff(Data("GIF87a".utf8)) == .gif)
        #expect(AllowedImageFormat.sniff(Data("RIFF\u{0010}\0\0\0WEBP".utf8)) == .webP)
        #expect(!AllowedImageFormat.isAllowedTypeIdentifier(UTType.heic.identifier as CFString))
        #expect(!AllowedImageFormat.isAllowedTypeIdentifier(UTType.heif.identifier as CFString))
        #expect(!AllowedImageFormat.matches(detectedType: UTType.heic.identifier as CFString, expected: .heic))
        #expect(!AllowedImageFormat.matches(detectedType: UTType.heif.identifier as CFString, expected: .heif))
        #expect(!RemoteImageFetch.remoteImageAcceptHeader.contains("heic"))
        #expect(!RemoteImageFetch.remoteImageAcceptHeader.contains("heif"))

        for sample in Self.disallowedFormatSamples() {
            #expect(AllowedImageFormat.sniff(sample.data) == nil, "Expected \(sample.name) to be rejected")
        }
    }

    @Test func disallowedFormatsNeverReachImageIODecodeAcrossAutomaticPaths() throws {
        var samples = Self.disallowedFormatSamples()
        samples.append(("real-tiff", try Self.validTIFFData()))

        for sample in samples {
            // 1. Attachment / emoji / sticker thumbnail path: must reject before createSource.
            var createdSource = false
            var createdThumbnail = false
            let thumb = MessageMediaThumbnailDecoder.decodeThumbnailImage(
                data: sample.data,
                targetPixelSize: 64,
                imageScale: 1,
                createSource: { _, _ in
                    createdSource = true
                    return nil
                },
                createThumbnail: { _, _ in
                    createdThumbnail = true
                    return nil
                }
            )
            #expect(thumb == nil, "Attachment thumbnail decoded \(sample.name)")
            #expect(!createdSource, "ImageIO source was created for \(sample.name)")
            #expect(!createdThumbnail, "ImageIO thumbnail was created for \(sample.name)")

            // 2. Avatar / group image / link preview path.
            #expect(
                RemoteImageDecoder.decodedDownsampledImage(from: sample.data, maxPixelSize: 64, scale: 1) == nil,
                "RemoteImageDecoder decoded \(sample.name)"
            )

            // 3. NSE notification avatar path.
            #expect(
                !NotificationCommunicationDecorator.isAllowedAvatarData(sample.data),
                "NSE avatar gate allowed \(sample.name)"
            )

            // 4. Animated GIF/WebP attachment path.
            #expect((try? AttachmentGIF.animatedSource(from: sample.data)) == nil, "AttachmentGIF accepted \(sample.name)")
        }

        // Control: a valid PNG still passes the NSE avatar gate.
        #expect(NotificationCommunicationDecorator.isAllowedAvatarData(try Self.validPNGData()))
    }

    @Test func receivedHEICAndHEIFRouteToTapToOpenInlineRowsWhileOutgoingPhotosTranscodeToJPEG() throws {
        let heic = MessageMediaAttachment(
            id: "recv-heic",
            reference: nil,
            fileName: "photo.heic",
            mediaType: "image/heic",
            dim: "1200x900",
            localData: nil
        )
        let heif = MessageMediaAttachment(
            id: "recv-heif",
            reference: nil,
            fileName: "photo.heif",
            mediaType: "image/heif",
            dim: "1200x900",
            localData: nil
        )
        let jpeg = MessageMediaAttachment(
            id: "recv-jpeg",
            reference: nil,
            fileName: "photo.jpg",
            mediaType: "image/jpeg",
            dim: "1200x900",
            localData: nil
        )
        var spoofedJPEGWithVerifiedHEIC = jpeg
        spoofedJPEGWithVerifiedHEIC.verifiedKind = .heic

        #expect(!heic.allowsAutomaticImageDecoding)
        #expect(!heif.allowsAutomaticImageDecoding)
        #expect(!spoofedJPEGWithVerifiedHEIC.allowsAutomaticImageDecoding)
        #expect(jpeg.allowsAutomaticImageDecoding)

        // Received HEIC/HEIF and verified-HEIC attachments stay off the automatic transcript gallery
        // and route into inline tap-to-open attachment rows (and Shared Media Files, not auto-decoded Media).
        #expect(!heic.isTranscriptGalleryMedia)
        #expect(!heif.isTranscriptGalleryMedia)
        #expect(!spoofedJPEGWithVerifiedHEIC.isTranscriptGalleryMedia)
        #expect(jpeg.isTranscriptGalleryMedia)

        let inlineRows = MessageMediaAttachment.inlineRows([heic, heif, jpeg, spoofedJPEGWithVerifiedHEIC], outgoing: false)
        #expect(inlineRows.map(\.item.id) == ["recv-heic", "recv-heif", "recv-jpeg"])

        #expect(!GroupSharedMediaItem(id: "1", attachment: heic, timestamp: 1, messageIdHex: "m1").isVisual)
        #expect(!GroupSharedMediaItem(id: "2", attachment: heif, timestamp: 1, messageIdHex: "m2").isVisual)
        #expect(GroupSharedMediaItem(id: "3", attachment: jpeg, timestamp: 1, messageIdHex: "m3").isVisual)

        // Fullscreen media gallery excludes non-automatic image formats.
        #expect(MessageMediaGallery(items: [heic], initialItem: heic, initialMediaData: nil) == nil)
        let mixedGallery = try #require(MessageMediaGallery(items: [jpeg, heic], initialItem: jpeg, initialMediaData: nil))
        #expect(mixedGallery.items.map(\.id) == [jpeg.id])

        // Outgoing user-picked photos still support HEIC/HEIF input and transcode to JPEG.
        #expect(MediaAttachmentPolicy.isSupported(mediaType: "image/heic"))
        #expect(MediaAttachmentPolicy.isSupported(mediaType: "image/heif"))
        let heicInput: Data
        if let realHEIC = Self.validHEICData() {
            #expect(AllowedImageFormat.sniff(realHEIC) == nil)
            heicInput = realHEIC
        } else {
            heicInput = try Self.validPNGData()
        }
        let outgoing = try MediaDraftProcessor.imageAttachment(from: heicInput, fileName: "IMG_0001.HEIC")
        #expect(outgoing.mediaType == "image/jpeg")
        #expect(AllowedImageFormat.sniff(outgoing.data) == .jpeg)
    }

    @Test func thumbnailDecoderPassesTypeHintAndRejectsMismatchAndDisallowedVerifiedKind() throws {
        let png = try Self.validPNGData()

        // Valid PNG passes the matching PNG type identifier hint to ImageIO.
        var capturedHint: String?
        let decoded = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: png,
            targetPixelSize: 16,
            imageScale: 1,
            verifiedKind: .png,
            createSource: { data, options in
                capturedHint = (options as NSDictionary)[kCGImageSourceTypeIdentifierHint] as? String
                return CGImageSourceCreateWithData(data as CFData, options)
            },
            createThumbnail: { source, options in
                CGImageSourceCreateThumbnailAtIndex(source, 0, options)
            }
        )
        #expect(decoded != nil)
        #expect(capturedHint == UTType.png.identifier)

        // When MDK verified a disallowed kind (e.g. HEIC, AVIF, or PDF), ImageIO is never called even for PNG bytes.
        #expect(AttachmentKindFfi.heic.allowedAutomaticImageType == nil)
        for disallowed in [AttachmentKindFfi.heic, .avif, .pdf, .mp4, .zip, .executable] {
            var sourceCalled = false
            let result = MessageMediaThumbnailDecoder.decodeThumbnailImage(
                data: png,
                targetPixelSize: 16,
                imageScale: 1,
                verifiedKind: disallowed,
                createSource: { _, _ in
                    sourceCalled = true
                    return nil
                },
                createThumbnail: { _, _ in nil }
            )
            #expect(result == nil)
            #expect(!sourceCalled, "MDK verifiedKind \(disallowed) must block before ImageIO")
        }

        // Type mismatch between MDK's verifiedKind (.jpeg) and CGImageSourceGetType (.png) is rejected before decode.
        var thumbnailCalledOnMismatch = false
        let mismatched = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: png,
            targetPixelSize: 16,
            imageScale: 1,
            verifiedKind: .jpeg,
            createSource: { data, options in
                CGImageSourceCreateWithData(data as CFData, options)
            },
            sourceType: { _ in UTType.png.identifier as CFString },
            createThumbnail: { _, _ in
                thumbnailCalledOnMismatch = true
                return nil
            }
        )
        #expect(mismatched == nil)
        #expect(!thumbnailCalledOnMismatch)
    }

    // MARK: - #1520 File-Name Spoofing & Shared IDN Detection

    @Test func receivedAttachmentPrefersMDKDisplayNameAndStripsBidiControls() {
        let refWithDisplayName = MediaAttachmentReferenceFfi(
            locators: [],
            ciphertextSha256: String(repeating: "a", count: 64),
            plaintextSha256: String(repeating: "b", count: 64),
            nonceHex: String(repeating: "c", count: 24),
            fileName: "../../invoice\u{202E}fdp.zip",
            mediaType: "application/zip",
            version: .v2,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil,
            displayName: "invoicefdp.zip"
        )
        let items = MessageMediaAttachment.displayItems(from: [refWithDisplayName], ownerId: "m1")
        #expect(items.first?.fileName == "invoicefdp.zip")

        // Fallback when displayName is empty still strips path traversal and bidi overrides.
        let fallbackRef = MediaAttachmentReferenceFfi(
            locators: [],
            ciphertextSha256: String(repeating: "a", count: 64),
            plaintextSha256: String(repeating: "b", count: 64),
            nonceHex: String(repeating: "c", count: 24),
            fileName: "folder/invoice\u{202E}fdp.zip",
            mediaType: "application/zip",
            version: .v2,
            sourceEpoch: 1,
            dim: nil,
            thumbhash: nil,
            displayName: ""
        )
        let fallbackItems = MessageMediaAttachment.displayItems(from: [fallbackRef], ownerId: "m2")
        #expect(fallbackItems.first?.fileName == "invoicefdp.zip")
        #expect(!(fallbackItems.first?.fileName.unicodeScalars.contains { $0.value == 0x202E } ?? true))
        // Unicode slash lookalikes (division slash, fullwidth solidus) also split to the leaf.
        #expect(MessageMediaAttachment.displayFileName("fake\u{2215}path\u{FF0F}report.pdf") == "report.pdf")
    }

    @Test func sharedInternationalizedHostCheckFlagsUnicodeAndPunycode() {
        #expect(!MessageExternalLinkConfirmation.isInternationalizedHost("example.com"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("xn--e1awd7f.example"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("sub.XN--bcher-kva.example"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("p\u{0430}ypal.com"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("münchen.example"))
    }
}
