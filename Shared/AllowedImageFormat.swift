import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Single allowlist and magic-byte pre-flight for automatic ImageIO decoding of
/// untrusted images (attachments, avatars, group images, custom emoji,
/// stickers, GIFs, link previews, and NSE notification avatars).
///
/// Only JPEG, PNG, GIF, and WebP reach `CGImageSourceCreateWithData`, always
/// paired with `kCGImageSourceTypeIdentifierHint` and verified against
/// `CGImageSourceGetType` before any decode call. Formats that pull in complex
/// container/video stacks or where ImageIO's historical codec bugs cluster
/// (HEIC/HEIF, AVIF, TIFF, RAW, PSD, EXR, JPEG 2000, JPEG XL, ICNS, BMP, ICO,
/// SVG, PDF) are rejected from their bytes before ImageIO ever inspects them.
nonisolated enum AllowedImageFormat {
    static let allowedTypeIdentifiers: Set<String> = Set(
        [UTType.jpeg, .png, .gif, .webP].map(\.identifier)
    )

    static func isAllowedTypeIdentifier(_ typeIdentifier: CFString?) -> Bool {
        guard let typeIdentifier else { return false }
        return allowedTypeIdentifiers.contains(typeIdentifier as String)
    }

    /// Sniffs the container magic bytes of `data` against the short automatic
    /// decode allowlist without invoking ImageIO.
    static func sniff(_ data: Data) -> UTType? {
        guard data.count >= 3 else { return nil }
        return data.withUnsafeBytes { raw -> UTType? in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress else { return nil }
            let count = raw.count

            // JPEG: FF D8 FF
            if bytes[0] == 0xFF, bytes[1] == 0xD8, bytes[2] == 0xFF {
                return .jpeg
            }

            // PNG (including APNG): 89 50 4E 47 0D 0A 1A 0A
            if count >= 8,
               bytes[0] == 0x89, bytes[1] == 0x50, bytes[2] == 0x4E, bytes[3] == 0x47,
               bytes[4] == 0x0D, bytes[5] == 0x0A, bytes[6] == 0x1A, bytes[7] == 0x0A {
                return .png
            }

            // GIF: GIF87a or GIF89a
            if count >= 6,
               bytes[0] == 0x47, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x38,
               (bytes[4] == 0x37 || bytes[4] == 0x39), bytes[5] == 0x61 {
                return .gif
            }

            // WebP: RIFF....WEBP
            if count >= 12,
               bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46,
               bytes[8] == 0x57, bytes[9] == 0x45, bytes[10] == 0x42, bytes[11] == 0x50 {
                return .webP
            }

            return nil
        }
    }

    /// Source options instructing ImageIO not to cache decoded pixels and to
    /// use only the expected container hint.
    static func sourceOptions(hint: UTType) -> [CFString: Any] {
        [
            kCGImageSourceShouldCache: false,
            kCGImageSourceTypeIdentifierHint: hint.identifier,
        ]
    }

    /// Verifies that ImageIO's detected `CGImageSourceGetType` is in the
    /// allowlist and matches the hinted container type.
    static func matches(detectedType: CFString?, expected: UTType) -> Bool {
        guard let detected = detectedType as String?,
              allowedTypeIdentifiers.contains(detected) else {
            return false
        }
        return detected == expected.identifier
    }
}
