import Foundation
import Testing
@testable import whitenoise_ios

final class IncomingShareHandoffTests {
    private let directory: URL
    private let later = Date().addingTimeInterval(IncomingShareHandoff.staleAge * 2)

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    }

    deinit {
        try? FileManager.default.removeItem(at: directory)
    }

    private func stage(_ names: [String]) throws -> IncomingShareHandoff.Batch {
        let batch = try IncomingShareHandoff.beginBatch(in: directory)
        for (index, name) in names.enumerated() {
            try Data(name.utf8).write(to: batch.fileURL(index: index, name: name))
        }
        return batch
    }

    private var batchCount: Int {
        (try? FileManager.default.contentsOfDirectory(atPath: directory.path).count) ?? 0
    }

    @Test func aCommittedShareIsClaimedInTheOrderItWasShared() throws {
        let names = (0..<12).map { "IMG_\($0).HEIC" }
        try stage(names).commit()

        let claimed = IncomingShareHandoff.claim(in: directory)

        #expect(claimed.map(\.lastPathComponent) == names)
        #expect(try claimed.map { String(decoding: try Data(contentsOf: $0), as: UTF8.self) } == names)
    }

    @Test func aSharedCopyIsClaimedWithItsContents() throws {
        let source = directory.appendingPathComponent("source.jpg")
        try Data("photo".utf8).write(to: source)
        let batch = try IncomingShareHandoff.beginBatch(in: directory)

        try batch.add(copyOf: source, index: 0, name: "IMG_1.JPG")
        try batch.commit()

        let claimed = IncomingShareHandoff.claim(in: directory)
        #expect(claimed.map(\.lastPathComponent) == ["IMG_1.JPG"])
        #expect(try claimed.map { try Data(contentsOf: $0) } == [Data("photo".utf8)])
    }

    #if targetEnvironment(simulator)
    @Test(.disabled("Data Protection attributes require a physical iOS device."))
    #else
    @Test
    #endif
    func aSharedCopyAndItsBatchUseCompleteFileProtection() throws {
        let source = directory.appendingPathComponent("source.jpg")
        try Data("photo".utf8).write(to: source)
        let parent = directory.deletingLastPathComponent()
        let parentProtection = try FileManager.default.attributesOfItem(atPath: parent.path)[.protectionKey]
            as? FileProtectionType
        let batch = try IncomingShareHandoff.beginBatch(in: directory)

        try batch.add(copyOf: source, index: 0, name: "IMG_1.JPG")

        let file = try batch.fileURL(index: 0, name: "IMG_1.JPG")
        for url in [directory, batch.staging, file.deletingLastPathComponent(), file] {
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            #expect(attributes[.protectionKey] as? FileProtectionType == .complete)
        }
        let parentProtectionAfter = try FileManager.default.attributesOfItem(atPath: parent.path)[.protectionKey]
            as? FileProtectionType
        #expect(parentProtectionAfter == parentProtection)
    }

    @Test func anItemThatFailsToCopyLeavesTheRestOfTheShare() throws {
        let source = directory.appendingPathComponent("source.jpg")
        try Data("photo".utf8).write(to: source)
        let missing = directory.appendingPathComponent("missing.jpg")
        let batch = try IncomingShareHandoff.beginBatch(in: directory)

        try batch.add(copyOf: source, index: 0, name: "IMG_1.JPG")
        #expect(throws: (any Error).self) { try batch.add(copyOf: missing, index: 1, name: "IMG_2.JPG") }
        try batch.add(copyOf: source, index: 2, name: "IMG_3.JPG")
        try batch.commit()

        let claimed = IncomingShareHandoff.claim(in: directory)
        #expect(claimed.map(\.lastPathComponent) == ["IMG_1.JPG", "IMG_3.JPG"])
        let slots = try FileManager.default.contentsOfDirectory(atPath: claimed[0].deletingLastPathComponent()
            .deletingLastPathComponent().path)
        #expect(Set(slots) == ["0", "2"])
    }

    @Test func aShareWithNothingCopiedIsNotCommitted() throws {
        let batch = try IncomingShareHandoff.beginBatch(in: directory)
        _ = try batch.fileURL(index: 0, name: "IMG_1.JPG")

        #expect(throws: (any Error).self) { try batch.commit() }
        batch.discard()

        #expect(IncomingShareHandoff.claim(in: directory).isEmpty)
        #expect(batchCount == 0)
    }

    @Test func aShareIsClaimedOnlyOnce() throws {
        try stage(["a.jpg"]).commit()

        #expect(IncomingShareHandoff.claim(in: directory).count == 1)
        #expect(IncomingShareHandoff.claim(in: directory).isEmpty)
    }

    @Test func aShareStillBeingCopiedIsNotClaimed() throws {
        let batch = try stage(["a.jpg"])

        #expect(IncomingShareHandoff.claim(in: directory).isEmpty)

        try batch.commit()
        #expect(IncomingShareHandoff.claim(in: directory).count == 1)
    }

    @Test func anOldShareIsNotClaimedAndIsRemoved() throws {
        try stage(["a.jpg"]).commit()

        #expect(IncomingShareHandoff.claim(in: directory, now: later).isEmpty)

        IncomingShareHandoff.removeStale(in: directory, now: later)
        #expect(batchCount == 0)
    }

    @Test func aClaimedFileWaitingForAChatIsKeptHoweverOld() throws {
        try stage(["a.jpg"]).commit()
        let claimed = IncomingShareHandoff.claim(in: directory)

        IncomingShareHandoff.removeStale(in: directory, now: later)

        #expect(claimed.allSatisfy { FileManager.default.fileExists(atPath: $0.path) })
    }

    @Test func aClaimedShareIsRemovedOnceItsFilesAreGone() throws {
        try stage(["a.jpg", "b.jpg"]).commit()
        let claimed = IncomingShareHandoff.claim(in: directory)

        IncomingFileInbox.remove([claimed[0]])
        IncomingShareHandoff.removeStale(in: directory, now: Date())
        #expect(batchCount == 1)

        IncomingFileInbox.remove([claimed[1]])
        IncomingShareHandoff.removeStale(in: directory, now: Date())
        #expect(batchCount == 0)
    }

    @Test func aClaimAnEndedProcessLeftIsRecoveredOnlyWhenAsked() throws {
        try stage(["a.jpg"]).commit()
        let unfinished = IncomingShareHandoff.claim(in: directory)

        let recovered = IncomingShareHandoff.claim(in: directory, recovering: true, now: later)

        #expect(recovered.map(\.lastPathComponent) == unfinished.map(\.lastPathComponent))
        #expect(IncomingShareHandoff.claim(in: directory).isEmpty)
    }

    @Test func sharedFileNamesCannotLeaveTheirSlot() throws {
        let batch = try IncomingShareHandoff.beginBatch(in: directory)

        for name in ["../../escape.jpg", "/etc/passwd", "...", "", String(repeating: "a", count: 500) + ".jpg"] {
            let url = try batch.fileURL(index: 0, name: name)
            #expect(url.deletingLastPathComponent().standardizedFileURL == batch.staging.appendingPathComponent("0").standardizedFileURL)
            #expect(!url.lastPathComponent.isEmpty && !url.lastPathComponent.hasPrefix("."))
            #expect(url.lastPathComponent.count < 200)
        }
    }

    @Test func onlyTheBareShareURLIsAHandoff() throws {
        let url = try #require(IncomingShareHandoff.url(scheme: "marmot"))

        #expect(IncomingShareHandoff.isHandoff(url))
        #expect(!IncomingShareHandoff.isHandoff(try #require(URL(string: "marmot://share/extra"))))
        #expect(!IncomingShareHandoff.isHandoff(try #require(URL(string: "marmot://chat/abc"))))
        #expect(!IncomingShareHandoff.isHandoff(URL(fileURLWithPath: "/share")))
    }
}
