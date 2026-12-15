import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Single allowlist and magic-byte pre-flight for automatic ImageIO decoding of
/// untrusted images (attachments, avatars, group images, custom emoji,
/// stickers, GIFs, link previews, and NSE notification avatars).
///
/// Only JPEG, PNG, GIF, WebP, and HEIC/HEIF reach `CGImageSourceCreateWithData`,
/// always paired with `kCGImageSourceTypeIdentifierHint` and verified against
/// `CGImageSourceGetType` before any decode call. Formats where ImageIO's
/// historical codec bugs cluster (TIFF, RAW, PSD, EXR, JPEG 2000, JPEG XL,
/// ICNS, BMP, ICO, SVG, PDF, AVIF) are rejected from their bytes before ImageIO
/// ever inspects them.
nonisolated enum AllowedImageFormat {
    static let allowedTypeIdentifiers: Set<String> = Set(
        [UTType.jpeg, .png, .heic, .heif, .gif, .webP].map(\.identifier)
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

            // HEIC / HEIF: ISO BMFF `ftyp` box at offset 4
            if count >= 12,
               bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
                return sniffHEIFBrand(bytes: bytes, count: count)
            }

            return nil
        }
    }

    private static func sniffHEIFBrand(bytes: UnsafePointer<UInt8>, count: Int) -> UTType? {
        let major = fourCC(bytes: bytes, offset: 8)
        let explicitMajor: UTType?
        switch major {
        case "heic", "heix", "hevc", "hevx":
            explicitMajor = .heic
        case "heif":
            explicitMajor = .heif
        case "mif1", "msf1":
            explicitMajor = nil
        default:
            return nil
        }

        // Scan compatible brands in the ftyp box (capped at 64 brands) for all
        // HEIF/HEIC major brands so any `avif`/`avis` compatible brand is
        // rejected even after a HEIC major brand, and generic `mif1`/`msf1`
        // containers require an explicit HEIC/HEIF compatible brand.
        let boxSize = Int(
            (UInt32(bytes[0]) << 24)
                | (UInt32(bytes[1]) << 16)
                | (UInt32(bytes[2]) << 8)
                | UInt32(bytes[3])
        )
        let endOffset = boxSize >= 16 ? min(boxSize, count) : count
        let cappedEnd = min(endOffset, 16 + 64 * 4)
        var hasHEIC = false
        var hasHEIF = false
        var offset = 16
        while offset + 4 <= cappedEnd {
            let brand = fourCC(bytes: bytes, offset: offset)
            if brand == "avif" || brand == "avis" {
                return nil
            }
            if brand == "heic" || brand == "heix" || brand == "hevc" || brand == "hevx" {
                hasHEIC = true
            } else if brand == "heif" {
                hasHEIF = true
            }
            offset += 4
        }

        if let explicitMajor {
            return explicitMajor
        }
        if hasHEIC { return .heic }
        if hasHEIF { return .heif }
        return nil
    }

    private static func fourCC(bytes: UnsafePointer<UInt8>, offset: Int) -> String {
        let scalars = (0..<4).map { UnicodeScalar(bytes[offset + $0]) }
        return String(String.UnicodeScalarView(scalars))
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
        if expected == .heic || expected == .heif {
            return detected == UTType.heic.identifier || detected == UTType.heif.identifier
        }
        return detected == expected.identifier
    }
}
