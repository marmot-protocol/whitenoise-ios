import Foundation
import ImageIO
import Testing
import UIKit
import UniformTypeIdentifiers

@testable import whitenoise_ios

@MainActor
struct MessageMediaThumbnailDecoderCoreTests {
    @Test func decoderDownsamplesLargeImages() async throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 120, height: 80))
        let sourceImage = renderer.image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 120, height: 80))
        }
        let data = try #require(sourceImage.pngData())

        let decoded = await MessageMediaThumbnailDecoder.image(data: data, maxPixelSize: 24, scale: 1)

        let image = try #require(decoded)
        #expect(max(image.size.width * image.scale, image.size.height * image.scale) <= 24)
    }

    @Test func decoderFailsClosedWhenImageIOSourceCreationFails() throws {
        let data = try sampleImageData()
        #expect(UIImage(data: data) != nil)

        var createThumbnailCalled = false
        let decoded = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: data,
            targetPixelSize: 24,
            imageScale: 1,
            createSource: { _, _ in nil },
            createThumbnail: { _, _ in
                createThumbnailCalled = true
                return nil
            }
        )

        #expect(decoded == nil)
        #expect(!createThumbnailCalled)
    }

    @Test func decoderFailsClosedWhenImageIOThumbnailCreationFails() throws {
        let data = try sampleImageData()
        #expect(UIImage(data: data) != nil)

        var thumbnailMaxPixelSize: Int?
        let decoded = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: data,
            targetPixelSize: 24,
            imageScale: 1,
            createSource: { data, options in
                CGImageSourceCreateWithData(data as CFData, options)
            },
            createThumbnail: { _, options in
                thumbnailMaxPixelSize = (options as NSDictionary)[kCGImageSourceThumbnailMaxPixelSize] as? Int
                return nil
            }
        )

        #expect(decoded == nil)
        #expect(thumbnailMaxPixelSize == 24)
    }

    @Test func thumbnailCacheCostIncludesDecodedBitmapAndSourceBytes() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 7))
        let image = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 7))
        }
        let sourceData = Data(repeating: 0x7f, count: 13)
        let cgImage = try #require(image.cgImage)
        let expectedCost = cgImage.bytesPerRow * cgImage.height + sourceData.count

        #expect(MessageMediaThumbnailDecoder.thumbnailCacheCost(for: image, sourceData: sourceData) == expectedCost)
    }

    @Test func thumbnailCacheCostWithNilSourceDataCountsOnlyDecodedBitmapBytes() throws {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 12, height: 7))
        let image = renderer.image { context in
            UIColor.blue.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 12, height: 7))
        }
        let cgImage = try #require(image.cgImage)
        let expectedBitmapCost = cgImage.bytesPerRow * cgImage.height

        #expect(MessageMediaThumbnailDecoder.thumbnailCacheCost(for: image, sourceData: nil) == expectedBitmapCost)
    }

    @Test func decoderRejectsDisallowedSourceTypeBeforeThumbnailing() throws {
        let data = try sampleImageData()
        #expect(UIImage(data: data) != nil)

        var createThumbnailCalled = false
        let decoded = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: data,
            targetPixelSize: 24,
            imageScale: 1,
            createSource: { data, options in
                CGImageSourceCreateWithData(data as CFData, options)
            },
            sourceType: { _ in UTType.svg.identifier as CFString },
            createThumbnail: { _, _ in
                createThumbnailCalled = true
                return nil
            }
        )

        #expect(decoded == nil)
        #expect(!createThumbnailCalled)
    }

    @Test func decoderRejectsNilSourceTypeBeforeThumbnailing() throws {
        let data = try sampleImageData()

        var createThumbnailCalled = false
        let decoded = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: data,
            targetPixelSize: 24,
            imageScale: 1,
            createSource: { data, options in
                CGImageSourceCreateWithData(data as CFData, options)
            },
            sourceType: { _ in nil },
            createThumbnail: { _, _ in
                createThumbnailCalled = true
                return nil
            }
        )

        #expect(decoded == nil)
        #expect(!createThumbnailCalled)
    }

    @Test func decoderThumbnailsAllowedRasterSourceType() throws {
        let data = try sampleImageData()

        var createThumbnailCalled = false
        let decoded = MessageMediaThumbnailDecoder.decodeThumbnailImage(
            data: data,
            targetPixelSize: 24,
            imageScale: 1,
            createSource: { data, options in
                CGImageSourceCreateWithData(data as CFData, options)
            },
            sourceType: { _ in UTType.png.identifier as CFString },
            createThumbnail: { source, options in
                createThumbnailCalled = true
                return CGImageSourceCreateThumbnailAtIndex(source, 0, options)
            }
        )

        #expect(decoded != nil)
        #expect(createThumbnailCalled)
    }

    /// A sender's image is sniffed, not trusted by its declared type: a TIFF
    /// (one of the many codecs ImageIO has beyond common photo formats) is
    /// refused even though the same picture as PNG decodes.
    @Test func decoderRefusesImageFormatsOutsideThePhotoAllowlist() async throws {
        let png = try sampleImageData()
        let tiff = try reencoded(png, as: .tiff)

        #expect(await MessageMediaThumbnailDecoder.image(data: png, maxPixelSize: 24, scale: 1) != nil)
        #expect(await MessageMediaThumbnailDecoder.image(data: tiff, maxPixelSize: 24, scale: 1) == nil)
    }

    /// A small file whose header declares more pixels than the budget (a
    /// decompression bomb) never reaches the thumbnailer; the same file within
    /// the budget does.
    @Test func decoderRefusesImagesWhoseHeaderDeclaresTooManyPixels() throws {
        let (width, height) = (12_000, 9_000)
        #expect(width * height > RemoteImageDecoder.maxRemoteImagePixels)
        func reachesThumbnailer(_ data: Data) -> Bool {
            var called = false
            _ = MessageMediaThumbnailDecoder.decodeThumbnailImage(
                data: data,
                targetPixelSize: 24,
                imageScale: 1,
                createSource: { data, options in CGImageSourceCreateWithData(data as CFData, options) },
                createThumbnail: { _, _ in
                    called = true
                    return nil
                }
            )
            return called
        }

        let bomb = try zeroPNG(width: width, height: height)
        #expect(bomb.count < 1_000_000)
        #expect(!reachesThumbnailer(bomb))
        #expect(reachesThumbnailer(try zeroPNG(width: 64, height: 64)))
    }

    private func reencoded(_ data: Data, as type: UTType) throws -> Data {
        let source = try #require(CGImageSourceCreateWithData(data as CFData, nil))
        let image = try #require(CGImageSourceCreateImageAtIndex(source, 0, nil))
        let output = NSMutableData()
        let destination = try #require(CGImageDestinationCreateWithData(output, type.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, image, nil)
        #expect(CGImageDestinationFinalize(destination))
        return output as Data
    }

    /// A grayscale PNG of all-zero pixels. Zeros compress about 1000:1, so a
    /// large one is a small file.
    private func zeroPNG(width: Int, height: Int) throws -> Data {
        func bigEndian(_ value: UInt32) -> [UInt8] { withUnsafeBytes(of: value.bigEndian, Array.init) }
        func chunk(_ type: String, _ body: [UInt8]) -> [UInt8] {
            let typed = Array(type.utf8) + body
            var crc: UInt32 = 0xFFFF_FFFF
            for byte in typed {
                crc ^= UInt32(byte)
                for _ in 0..<8 { crc = crc & 1 == 1 ? (crc >> 1) ^ 0xEDB8_8320 : crc >> 1 }
            }
            return bigEndian(UInt32(body.count)) + typed + bigEndian(~crc)
        }
        // Each row is a filter byte and one byte per pixel, all zero.
        let rawCount = (width + 1) * height
        let deflated = try (Data(count: rawCount) as NSData).compressed(using: .zlib) as Data
        // The Adler-32 of n zero bytes is (n mod 65521) << 16 | 1.
        let adler = UInt32(rawCount % 65_521) << 16 | 1
        let header = bigEndian(UInt32(width)) + bigEndian(UInt32(height)) + [8, 0, 0, 0, 0]
        let signature: [UInt8] = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]
        return Data(signature + chunk("IHDR", header)
            + chunk("IDAT", [0x78, 0x9C] + Array(deflated) + bigEndian(adler)) + chunk("IEND", []))
    }

    private func sampleImageData() throws -> Data {
        let renderer = UIGraphicsImageRenderer(size: CGSize(width: 32, height: 20))
        let image = renderer.image { context in
            UIColor.green.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 32, height: 20))
        }
        return try #require(image.pngData())
    }
}
