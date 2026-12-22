import Foundation

nonisolated struct MessageLinkCopyAccessibilityAction: Equatable, Hashable {
    let title: String
    let target: MessageLinkTarget

    static func actions(in blocks: [MarkdownDisplayBlock]?) -> [MessageLinkCopyAccessibilityAction] {
        let targets = MessageLinkTarget.targets(in: blocks)
        guard !targets.isEmpty else { return [] }
        let titles = MessageLinkTarget.accessibilityActionTitles(for: targets)
        return zip(titles, targets).map { MessageLinkCopyAccessibilityAction(title: $0, target: $1) }
    }
}

nonisolated struct MessageLinkTarget: Equatable, Hashable {
    private static let maxDisplayCharacters = 64

    let url: URL
    let copyText: String

    init?(url: URL) {
        guard let copyText = MessageLinkPolicy.copyText(for: url) else { return nil }
        self.url = url
        self.copyText = copyText
    }

    static func targets(
        in blocks: [MarkdownDisplayBlock]?,
        includeImageLinks: Bool = true
    ) -> [MessageLinkTarget] {
        guard let blocks else { return [] }
        var seen = Set<String>()
        var targets: [MessageLinkTarget] = []
        visitTargets(in: blocks, includeImageLinks: includeImageLinks) { target in
            if seen.insert(target.copyText).inserted {
                targets.append(target)
            }
            return true
        }
        return targets
    }

    static func accessibilityActionTitles(for targets: [MessageLinkTarget]) -> [String] {
        guard targets.count > 1 else { return targets.map { _ in L10n.string("Copy Link") } }
        var occurrences: [String: Int] = [:]
        let displays = targets.map(\.displayText)
        let counts = Dictionary(displays.map { ($0, 1) }, uniquingKeysWith: +)
        return displays.map { display in
            guard counts[display, default: 0] > 1 else { return L10n.formatted("Copy Link: %@", display) }
            let occurrence = occurrences[display, default: 0] + 1
            occurrences[display] = occurrence
            return L10n.formatted("Copy Link: %@", "\(display) (\(occurrence))")
        }
    }

    var displayText: String {
        let sanitized = ContentSanitizer.textRun(Self.displaySource(for: url))
        guard sanitized.count > Self.maxDisplayCharacters else { return sanitized }
        let prefixCount = (Self.maxDisplayCharacters - 1) / 2
        let suffixCount = Self.maxDisplayCharacters - 1 - prefixCount
        return "\(sanitized.prefix(prefixCount))…\(sanitized.suffix(suffixCount))"
    }

    private static func displaySource(for url: URL) -> String {
        guard let host = url.host(percentEncoded: false), !host.isEmpty else { return url.absoluteString }
        let path = url.path(percentEncoded: false)
        var source = host + (path == "/" ? "" : path)
        if let query = url.query(percentEncoded: false), !query.isEmpty {
            source += "?\(query)"
        }
        return source
    }

    /// Visit in display order. Return false from the visitor to stop at the first match.
    @discardableResult
    static func visitTargets(
        in blocks: [MarkdownDisplayBlock],
        includeImageLinks: Bool,
        _ visit: (MessageLinkTarget) -> Bool
    ) -> Bool {
        for block in blocks {
            switch block {
            case .paragraph(let text), .heading(let text):
                for run in text.runs {
                    guard let link = run.link else { continue }
                    if !includeImageLinks, run[MarkdownImageLinkAttribute.self] == true { continue }
                    if let target = MessageLinkTarget(url: link), !visit(target) { return false }
                }
            case .blockQuote(let nested):
                if !visitTargets(in: nested, includeImageLinks: includeImageLinks, visit) { return false }
            case .list(let items, _):
                for item in items {
                    if !visitTargets(in: item.blocks, includeImageLinks: includeImageLinks, visit) { return false }
                }
            case .codeBlock, .thematicBreak:
                break
            }
        }
        return true
    }
}
