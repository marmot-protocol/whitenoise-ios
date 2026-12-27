import Foundation

nonisolated struct LinkPreviewMetadata: Codable, Equatable, Sendable {
    static let maximumTitleLength = 200
    static let maximumScannedBytes = 2 * 1024 * 1024

    private static let titleKeys = ["og:title", "twitter:title"]
    private static let imageKeys = [
        "og:image:secure_url",
        "og:image",
        "og:image:url",
        "twitter:image",
        "twitter:image:src",
    ]

    let title: String?
    let imageURL: URL?
    var summary: String? = nil

    static func previewURL(in blocks: [MarkdownDisplayBlock]?) -> URL? {
        guard let blocks else { return nil }
        var preview: URL?
        MessageLinkTarget.visitTargets(in: blocks, includeImageLinks: false) { target in
            guard ContentSanitizer.imageURL(target.url.absoluteString) != nil else { return true }
            preview = target.url
            return false
        }
        return preview
    }

    static func parse(html data: Data, baseURL: URL) -> LinkPreviewMetadata? {
        let html = String(decoding: data.prefix(maximumScannedBytes), as: UTF8.self)
        let head = html.firstRange(of: /<\/head\s*>/.ignoresCase()).map { String(html[..<$0.lowerBound]) } ?? html
        let properties = metaProperties(in: head)

        let title = (titleKeys.lazy.compactMap { properties[$0] }.first ?? documentTitle(in: head))
            .flatMap { ContentSanitizer.compactSingleLine(decodeEntities($0), maxLength: maximumTitleLength) }
        let imageURL = imageKeys.lazy
            .compactMap { properties[$0] }
            .compactMap { resolvedImageURL(decodeEntities($0), baseURL: baseURL) }
            .first

        let summary = ["og:description", "twitter:description", "description"]
            .lazy.compactMap { properties[$0] }
            .compactMap { ContentSanitizer.compactSingleLine(decodeEntities($0), maxLength: 400) }.first
        guard title != nil || imageURL != nil || summary != nil else { return nil }
        return LinkPreviewMetadata(title: title, imageURL: imageURL, summary: summary)
    }

    private static func metaProperties(in head: String) -> [String: String] {
        var properties: [String: String] = [:]
        for tag in tags("meta", in: head) {
            let attributes = attributes(in: tag)
            guard let key = (attributes["property"] ?? attributes["name"])?.lowercased(),
                  let content = attributes["content"],
                  properties[key] == nil
            else { continue }
            properties[key] = content
        }
        return properties
    }

    private static func attributes(in tag: Substring.UnicodeScalarView) -> [String: String] {
        let endsWord = { (scalar: Unicode.Scalar) in
            scalar.properties.isWhitespace || scalar == "\"" || scalar == "'"
        }
        var attributes: [String: String] = [:]
        var rest = tag
        while !rest.isEmpty {
            let name = rest.prefix { !endsWord($0) && $0 != "=" }
            rest = rest[name.endIndex...].drop(while: endsWord)
            guard rest.first == "=" else { continue }
            rest = rest.dropFirst().drop(while: \.properties.isWhitespace)
            let value: Substring.UnicodeScalarView
            if let quote = rest.first, quote == "\"" || quote == "'" {
                rest = rest.dropFirst()
                guard let end = rest.firstIndex(of: quote) else { continue }
                value = rest[..<end]
                rest = rest[end...].dropFirst()
            } else {
                value = rest.prefix { !endsWord($0) }
                guard !value.isEmpty else { break }
                rest = rest[value.endIndex...]
            }
            let key = Substring(name).lowercased()
            if attributes[key] == nil { attributes[key] = String(value) }
        }
        return attributes
    }

    private static func documentTitle(in head: String) -> String? {
        for tag in tags("title", in: head) {
            let text = head.unicodeScalars[tag.endIndex...].dropFirst().prefix { $0 != "<" }
            if tagName(head.unicodeScalars[text.endIndex...].dropFirst()) == "/title" { return String(text) }
        }
        return nil
    }

    /// What stands between the `<` and the `>` of each such tag. This and `attributes(in:)` only move
    /// forward, so the time grows with an untrusted page's size and no faster. A pattern would look
    /// for the `>` again from every `<`, and for the `=` from every letter.
    private static func tags(_ name: String, in head: String) -> [Substring.UnicodeScalarView] {
        var tags: [Substring.UnicodeScalarView] = []
        var rest = head.unicodeScalars[...]
        while let open = rest.firstIndex(of: "<") {
            rest = rest[open...].dropFirst()
            guard tagName(rest) == name else { continue }
            guard let close = rest.firstIndex(of: ">") else { break }
            tags.append(rest[..<close])
            rest = rest[close...].dropFirst()
        }
        return tags
    }

    private static func tagName(_ tag: Substring.UnicodeScalarView) -> String {
        Substring(tag.prefix { !$0.properties.isWhitespace && $0 != "<" && $0 != ">" }).lowercased()
    }

    private static func resolvedImageURL(_ raw: String, baseURL: URL) -> URL? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.utf8.count <= ContentSanitizer.maxImageURLLength,
              let resolved = URL(string: trimmed, relativeTo: baseURL)?.absoluteURL
        else { return nil }
        return ContentSanitizer.imageURL(resolved.absoluteString)
    }

    static func decodeEntities(_ text: String) -> String {
        guard text.contains("&") else { return text }
        return text.replacing(/&(#[xX][0-9A-Fa-f]{1,6}|#[0-9]{1,7}|[A-Za-z]{2,6});/) { match in
            let entity = match.output.1
            switch entity.lowercased() {
            case "amp": return "&"
            case "lt": return "<"
            case "gt": return ">"
            case "quot": return "\""
            case "apos": return "'"
            case "nbsp": return " "
            default: break
            }
            let scalarValue: UInt32? = if entity.hasPrefix("#x") || entity.hasPrefix("#X") {
                UInt32(entity.dropFirst(2), radix: 16)
            } else if entity.hasPrefix("#") {
                UInt32(entity.dropFirst())
            } else {
                nil
            }
            guard let scalarValue, let scalar = Unicode.Scalar(scalarValue) else { return String(match.output.0) }
            return String(Character(scalar))
        }
    }
}
