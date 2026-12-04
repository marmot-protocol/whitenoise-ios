import Foundation
import Testing
@testable import whitenoise_ios

final class IncomingFileInboxTests {
    private let directory: URL
    private let file: URL
    private let later = Date().addingTimeInterval(IncomingFileInbox.staleAge * 2)

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        file = directory.appendingPathComponent("shared.zip")
        try Data("x".utf8).write(to: file)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    @Test func aFileThatJustArrivedSurvivesItsSourceModificationDate() throws {
        let sourceModified = Date().addingTimeInterval(-IncomingFileInbox.staleAge * 2)
        try FileManager.default.setAttributes([.modificationDate: sourceModified], ofItemAtPath: file.path)

        IncomingFileInbox.removeStale(keeping: [], in: directory, now: Date())

        #expect(FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aFileThatArrivedLongAgoIsRemoved() {
        IncomingFileInbox.removeStale(keeping: [], in: directory, now: later)

        #expect(!FileManager.default.fileExists(atPath: file.path))
    }

    @Test func aPendingFileIsKeptHoweverLongAgoItArrived() {
        IncomingFileInbox.removeStale(keeping: [file], in: directory, now: later)

        #expect(FileManager.default.fileExists(atPath: file.path))
    }
}
