import Foundation

nonisolated struct IncomingFileShare: Identifiable, Equatable {
    let id: UUID
    private(set) var urls: [URL]

    init(id: UUID = UUID(), urls: [URL]) {
        self.id = id
        self.urls = urls
    }

    func receiving(_ urls: [URL]) -> IncomingFileShare {
        var share = self
        for url in urls where !share.urls.contains(url) { share.urls.append(url) }
        return share
    }
}

nonisolated enum IncomingFileInbox {
    static let staleAge: TimeInterval = 60 * 60

    static var defaultDirectory: URL? {
        FileManager.default.urls(for: .documentDirectory, in: .userDomainMask).first?
            .appendingPathComponent("Inbox", isDirectory: true)
    }

    static var sharedItemsDirectory: URL? {
        AppContainerConfig.sharedBase().map(IncomingShareHandoff.directory(inContainer:))
    }

    static func removeAllStale(keeping pending: [URL]) {
        removeStale(keeping: pending)
        if let sharedItemsDirectory {
            IncomingShareHandoff.removeStale(in: sharedItemsDirectory)
        }
    }

    static func remove(_ urls: [URL]) {
        for url in urls where url.isFileURL {
            try? FileManager.default.removeItem(at: url)
        }
    }

    static func removeStale(keeping pending: [URL], in directory: URL? = defaultDirectory, now: Date = Date()) {
        let arrivalKeys: Set<URLResourceKey> = [.addedToDirectoryDateKey, .creationDateKey]
        guard let directory,
              let contents = try? FileManager.default.contentsOfDirectory(
                  at: directory,
                  includingPropertiesForKeys: Array(arrivalKeys)
              ) else { return }
        let kept = Set(pending.map(\.standardizedFileURL))
        for url in contents where !kept.contains(url.standardizedFileURL) {
            let values = try? url.resourceValues(forKeys: arrivalKeys)
            if let arrived = values?.addedToDirectoryDate ?? values?.creationDate,
               now.timeIntervalSince(arrived) < staleAge { continue }
            try? FileManager.default.removeItem(at: url)
        }
    }
}
