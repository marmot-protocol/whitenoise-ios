import Foundation

nonisolated enum IncomingShareHandoff {
    static let urlHost = "share"
    static let staleAge: TimeInterval = 60 * 60

    private static let claimedSuffix = ".claimed"
    private static let maxFileNameLength = 120
    private static let protection: [FileAttributeKey: Any] = [.protectionKey: FileProtectionType.complete]

    static func directory(inContainer container: URL) -> URL {
        container
            .appendingPathComponent("White Noise", isDirectory: true)
            .appendingPathComponent("Incoming Shares", isDirectory: true)
    }

    static func url(scheme: String) -> URL? {
        var components = URLComponents()
        components.scheme = scheme
        components.host = urlHost
        return components.url
    }

    static func isHandoff(_ url: URL) -> Bool {
        !url.isFileURL && url.host?.lowercased() == urlHost && url.pathComponents.filter { $0 != "/" }.isEmpty
    }

    struct Batch {
        let staging: URL
        let destination: URL

        func fileURL(index: Int, name: String) throws -> URL {
            let slot = staging.appendingPathComponent(String(index), isDirectory: true)
            try FileManager.default.createDirectory(
                at: slot,
                withIntermediateDirectories: true,
                attributes: IncomingShareHandoff.protection
            )
            return slot.appendingPathComponent(IncomingShareHandoff.fileName(name), isDirectory: false)
        }

        func add(copyOf source: URL, index: Int, name: String) throws {
            let destination = try fileURL(index: index, name: name)
            do {
                try FileManager.default.copyItem(at: source, to: destination)
                try FileManager.default.setAttributes(IncomingShareHandoff.protection, ofItemAtPath: destination.path)
            } catch {
                try? FileManager.default.removeItem(at: destination.deletingLastPathComponent())
                throw error
            }
        }

        func commit() throws {
            guard !IncomingShareHandoff.sharedFiles(in: staging).isEmpty else { throw CocoaError(.fileReadUnknown) }
            try FileManager.default.moveItem(at: staging, to: destination)
        }

        func discard() {
            try? FileManager.default.removeItem(at: staging)
        }
    }

    static func beginBatch(in directory: URL, id: UUID = UUID()) throws -> Batch {
        let staging = directory.appendingPathComponent("." + id.uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes(protection, ofItemAtPath: directory.path)
        try FileManager.default.createDirectory(at: staging, withIntermediateDirectories: false, attributes: protection)
        return Batch(staging: staging, destination: directory.appendingPathComponent(id.uuidString, isDirectory: true))
    }

    static func fileName(_ suggested: String) -> String {
        let cleaned = suggested
            .components(separatedBy: CharacterSet(charactersIn: "/:\\").union(.controlCharacters))
            .joined(separator: "-")
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: ".")))
        guard !cleaned.isEmpty else { return "Attachment" }
        guard cleaned.count > maxFileNameLength else { return cleaned }
        let ext = (cleaned as NSString).pathExtension
        let stem = String((cleaned as NSString).deletingPathExtension.prefix(maxFileNameLength))
        return ext.isEmpty ? stem : stem + "." + ext
    }

    static func claim(in directory: URL, recovering: Bool = false, now: Date = Date()) -> [URL] {
        let fileManager = FileManager.default
        var claimedBatches: [URL] = []
        for batch in entries(in: directory) {
            if isClaimed(batch.url) {
                if recovering { claimedBatches.append(batch.url) }
                continue
            }
            guard isCommitted(batch.url), now.timeIntervalSince(batch.arrived) < staleAge else { continue }
            let claimed = directory.appendingPathComponent(batch.url.lastPathComponent + claimedSuffix, isDirectory: true)
            guard (try? fileManager.moveItem(at: batch.url, to: claimed)) != nil else { continue }
            claimedBatches.append(claimed)
        }
        return claimedBatches.flatMap(sharedFiles(in:))
    }

    static func removeStale(in directory: URL, now: Date = Date()) {
        for batch in entries(in: directory) {
            let remove = isClaimed(batch.url)
                ? sharedFiles(in: batch.url).isEmpty
                : now.timeIntervalSince(batch.arrived) >= staleAge
            if remove { try? FileManager.default.removeItem(at: batch.url) }
        }
    }

    private static func isCommitted(_ url: URL) -> Bool {
        UUID(uuidString: url.lastPathComponent) != nil
    }

    private static func isClaimed(_ url: URL) -> Bool {
        let name = url.lastPathComponent
        return name.hasSuffix(claimedSuffix) && UUID(uuidString: String(name.dropLast(claimedSuffix.count))) != nil
    }

    private static func entries(in directory: URL) -> [(url: URL, arrived: Date)] {
        guard let contents = try? FileManager.default.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.creationDateKey]
        ) else { return [] }
        return contents
            .map { url in (url, (try? url.resourceValues(forKeys: [.creationDateKey]))?.creationDate ?? .distantPast) }
            .sorted { $0.1 == $1.1 ? $0.0.lastPathComponent < $1.0.lastPathComponent : $0.1 < $1.1 }
    }

    private static func sharedFiles(in batch: URL) -> [URL] {
        let fileManager = FileManager.default
        guard let slots = try? fileManager.contentsOfDirectory(at: batch, includingPropertiesForKeys: nil) else { return [] }
        return slots
            .compactMap { slot in Int(slot.lastPathComponent).map { ($0, slot) } }
            .sorted { $0.0 < $1.0 }
            .compactMap { _, slot in
                (try? fileManager.contentsOfDirectory(at: slot, includingPropertiesForKeys: nil))?
                    .first { !$0.hasDirectoryPath }
            }
    }
}
