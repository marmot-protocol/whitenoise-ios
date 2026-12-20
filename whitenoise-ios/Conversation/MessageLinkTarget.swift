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
        collectTargets(in: blocks, includeImageLinks: includeImageLinks, seen: &seen, into: &targets)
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

    private static func collectTargets(
        in blocks: [MarkdownDisplayBlock],
        includeImageLinks: Bool,
        seen: inout Set<String>,
        into targets: inout [MessageLinkTarget]
    ) {
        for block in blocks {
            switch block {
            case .paragraph(let text), .heading(let text):
                for run in text.runs {
                    guard let link = run.link else { continue }
                    if !includeImageLinks, run[MarkdownImageLinkAttribute.self] == true { continue }
                    guard let target = MessageLinkTarget(url: link),
                          seen.insert(target.copyText).inserted
                    else { continue }
                    targets.append(target)
                }
            case .blockQuote(let nested):
                collectTargets(in: nested, includeImageLinks: includeImageLinks, seen: &seen, into: &targets)
            case .list(let items, _):
                for item in items {
                    collectTargets(in: item.blocks, includeImageLinks: includeImageLinks, seen: &seen, into: &targets)
                }
            case .codeBlock, .thematicBreak:
                break
            }
        }
    }
}
