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
        #expect(AllowedImageFormat.sniff(Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63])) == .heic)
        #expect(AllowedImageFormat.sniff(Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31, 0x00, 0x00, 0x00, 0x00, 0x68, 0x65, 0x69, 0x63])) == .heic)
        #expect(AllowedImageFormat.sniff(Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31, 0x00, 0x00, 0x00, 0x00, 0x68, 0x65, 0x69, 0x66])) == .heif)
        // Generic mif1 with no explicit HEIC/HEIF brand is rejected.
        #expect(AllowedImageFormat.sniff(Data([0x00, 0x00, 0x00, 0x10, 0x66, 0x74, 0x79, 0x70, 0x6D, 0x69, 0x66, 0x31])) == nil)
        // HEIC major brand carrying an AVIF compatible brand is rejected.
        #expect(AllowedImageFormat.sniff(Data([0x00, 0x00, 0x00, 0x14, 0x66, 0x74, 0x79, 0x70, 0x68, 0x65, 0x69, 0x63, 0x00, 0x00, 0x00, 0x00, 0x61, 0x76, 0x69, 0x66])) == nil)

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

        // When MDK verified a disallowed kind (e.g. AVIF or PDF), ImageIO is never called even for PNG bytes.
        for disallowed in [AttachmentKindFfi.avif, .pdf, .mp4, .zip, .executable] {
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

    @MainActor
    @Test func remoteAvatarCacheScopesByAccountAndRejectsBlockedProfileBeforeFetchOrCacheHit() async throws {
        RemoteAvatarImageLoader.clearCaches()
        RemoteAvatarImageLoader.clearBlockedAccounts()
        defer {
            RemoteAvatarImageLoader.clearCaches()
            RemoteAvatarImageLoader.clearBlockedAccounts()
        }

        let png = try Self.validPNGData()
        let url = try #require(URL(string: "https://cdn.example/avatar-\(UUID().uuidString).png"))
        let viewerA = String(repeating: "a", count: 64)
        let viewerB = String(repeating: "b", count: 64)
        let peer = String(repeating: "c", count: 64)

        var fetchCount = 0
        RemoteAvatarImageLoader.updateBlockedAccounts([], forAccount: viewerA)
        _ = try await RemoteAvatarImageLoader.image(
            for: url,
            maxPixelSize: 32,
            scale: 1,
            viewerAccountRef: viewerA,
            profileAccountIdHex: peer,
            fetch: { _ in
                fetchCount += 1
                return png
            }
        )
        #expect(fetchCount == 1)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 32, viewerAccountRef: viewerA, profileAccountIdHex: peer) != nil)
        // A different viewer account does not inherit viewerA's cached avatar entry.
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 32, viewerAccountRef: viewerB, profileAccountIdHex: peer) == nil)

        // Blocking the peer immediately hides the cached hit and rejects fetches without dialing.
        RemoteAvatarImageLoader.updateBlockedAccounts([peer], forAccount: viewerA)
        #expect(RemoteAvatarImageLoader.cachedImage(for: url, maxPixelSize: 32, viewerAccountRef: viewerA, profileAccountIdHex: peer) == nil)
        await #expect(throws: MarmotKitError.HeldForBlockedAccount) {
            _ = try await RemoteAvatarImageLoader.image(
                for: url,
                maxPixelSize: 32,
                scale: 1,
                viewerAccountRef: viewerA,
                profileAccountIdHex: peer,
                fetch: { _ in
                    fetchCount += 1
                    return png
                }
            )
        }
        #expect(fetchCount == 1)
    }

    @Test func sharedInternationalizedHostCheckFlagsUnicodeAndPunycode() {
        #expect(!MessageExternalLinkConfirmation.isInternationalizedHost("example.com"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("xn--e1awd7f.example"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("sub.XN--bcher-kva.example"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("p\u{0430}ypal.com"))
        #expect(MessageExternalLinkConfirmation.isInternationalizedHost("münchen.example"))
    }
}
