import CoreGraphics
import Foundation

/// The interoperable text envelope used for GIPHY-backed chat messages. This
/// lives in Shared so the main app and notification extension never expose a
/// remote CDN URL as user-facing message text.
nonisolated struct RemoteGiphyMedia: Equatable, Sendable {
    static let maximumWireTextLength = 2_304
    static let maximumAttributionLength = 80

    let url: URL
    let width: Int
    let height: Int
    let attribution: String?

    var wireText: String {
        let credit = attribution.map { "via GIPHY · \($0)" } ?? "via GIPHY"
        return "\(url.absoluteString)\n\(credit)"
    }

    var aspectRatio: CGFloat {
        CGFloat(max(1, width)) / CGFloat(max(1, height))
    }

    private static let whitespaces = CharacterSet.whitespaces
    private static let httpsPrefixUTF8: [UInt8] = Array("https://".utf8)

    static func parse(wireText: String) -> RemoteGiphyMedia? {
        let utf8 = wireText.utf8
        guard hasHTTPSPrefix(utf8, from: utf8.startIndex),
              wireText.index(
                  wireText.startIndex,
                  offsetBy: maximumWireTextLength + 1,
                  limitedBy: wireText.endIndex
              ) == nil,
              utf8.contains(0x0A),
              let splitIndex = wireText.firstIndex(of: "\n")
        else { return nil }

        let firstLine = wireText[..<splitIndex]
        let secondLine = wireText[wireText.index(after: splitIndex)...]
        guard secondLine == "via GIPHY" || secondLine.hasPrefix("via GIPHY · "),
              let url = validatedMediaURL(String(firstLine))
        else { return nil }

        let attribution: String?
        if secondLine == "via GIPHY" {
            attribution = nil
        } else {
            let raw = String(secondLine.dropFirst("via GIPHY · ".count))
            guard let sanitized = ContentSanitizer.singleLine(
                raw,
                maxLength: maximumAttributionLength
            ), sanitized == raw else { return nil }
            attribution = sanitized
        }
        return RemoteGiphyMedia(url: url, width: 4, height: 3, attribution: attribution)
    }

    /// The one-line label every preview surface (chat list, reply preview,
    /// notification body) shows for a GIPHY message, or nil when `text` is not
    /// an envelope.
    static func envelopePreviewText(for text: String) -> String? {
        isEnvelopeText(text) ? L10n.string("GIF via GIPHY") : nil
    }

    /// Whether peer text is a GIPHY envelope for display purposes. Looser than
    /// `parse(wireText:)`, which needs the credit line intact to recover
    /// attribution: an envelope whose credit line is missing, unrecognized, or
    /// clipped upstream still has to degrade to the label instead of rendering
    /// the remote CDN URL as message text.
    static func isEnvelopeText(_ text: String) -> Bool {
        guard let contentStart = firstNonWhitespaceIndex(in: text),
              hasHTTPSPrefix(text.utf8, from: contentStart),
              text.index(
                  text.startIndex,
                  offsetBy: maximumWireTextLength + 1,
                  limitedBy: text.endIndex
              ) == nil
        else { return false }

        let firstLineEnd = text.firstIndex(of: "\n") ?? text.endIndex
        let trimmedFirstLine = String(text[contentStart..<firstLineEnd]).trimmingCharacters(in: .whitespaces)
        return isMediaURLShape(trimmedFirstLine)
    }

    /// Advances past leading `.whitespaces` (not newlines) without allocating,
    /// returning `nil` if leading whitespace alone exceeds `maximumWireTextLength`.
    private static func firstNonWhitespaceIndex(in text: String) -> String.Index? {
        let utf8 = text.utf8
        var index = utf8.startIndex
        var skipped = 0
        while index < utf8.endIndex {
            let byte = utf8[index]
            if byte == 0x20 || byte == 0x09 {
                skipped += 1
                if skipped > maximumWireTextLength { return nil }
                index = utf8.index(after: index)
            } else if byte < 0x80 {
                break
            } else {
                let scalar = text.unicodeScalars[index]
                guard whitespaces.contains(scalar) else { break }
                skipped += 1
                if skipped > maximumWireTextLength { return nil }
                index = text.unicodeScalars.index(after: index)
            }
        }
        return index
    }

    private static func hasHTTPSPrefix(_ utf8: String.UTF8View, from start: String.Index) -> Bool {
        var index = start
        let end = utf8.endIndex
        for expected in httpsPrefixUTF8 {
            guard index < end else { return false }
            let byte = utf8[index]
            let normalized = (byte >= 0x41 && byte <= 0x5A) ? (byte | 0x20) : byte
            guard normalized == expected else { return false }
            index = utf8.index(after: index)
        }
        return true
    }

    /// Scheme/host shape of an envelope's media URL, without the path checks
    /// `validatedMediaURL` applies, so a URL clipped before its extension is
    /// still recognized as GIF media.
    private static func isMediaURLShape(_ raw: String) -> Bool {
        guard raw.utf8.count <= ContentSanitizer.maxImageURLLength,
              let components = URLComponents(string: raw),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let host = components.host?.lowercased(),
              isAllowedMediaHost(host)
        else { return false }
        return true
    }

    static func validatedMediaURL(_ raw: String) -> URL? {
        guard raw.count <= ContentSanitizer.maxImageURLLength,
              let url = URL(string: raw),
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              components.scheme?.lowercased() == "https",
              components.user == nil,
              components.password == nil,
              components.port == nil,
              let host = components.host?.lowercased(),
              isAllowedMediaHost(host),
              ["mp4", "gif", "webp"].contains(url.pathExtension.lowercased()),
              ContentSanitizer.imageURL(raw) != nil
        else { return nil }
        return url
    }

    private static func isAllowedMediaHost(_ host: String) -> Bool {
        guard host.hasSuffix(".giphy.com") else { return false }
        let label = String(host.dropLast(".giphy.com".count))
        if label == "media" || label == "i" { return true }
        guard label.hasPrefix("media") else { return false }
        let suffix = label.dropFirst("media".count)
        return !suffix.isEmpty && suffix.allSatisfy(\.isNumber)
    }
}
