import Foundation
import MarmotKit
import Testing
import UIKit
import UniformTypeIdentifiers
@testable import whitenoise_ios

@MainActor
final class ComposerAttachmentsTests {
    private let composer = ConversationComposerState()
    private let toasts = ToastState()
    private let navigation = NavigationState()
    private let route = VisibleChatRoute(accountRef: "me", groupIdHex: hex("aa"))
    private let directory = FileManager.default.temporaryDirectory
        .appendingPathComponent("ComposerAttachmentsTests-\(UUID().uuidString)", isDirectory: true)

    init() throws {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // A notice then stays until the next one.
        toasts.setVisible(false)
        composer.didRestorePersistedDraft = true
    }

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func attachments(
        takesMedia: @escaping () -> Bool = { true },
        admitsAttachments: @escaping () -> Bool = { true },
        isOnScreen: @escaping () -> Bool = { true }
    ) -> ComposerAttachments {
        ComposerAttachments(
            composer: composer, toasts: toasts, analytics: ProductAnalyticsRecorder(), navigation: navigation,
            chat: .init(takesMedia: takesMedia, admitsAttachments: admitsAttachments, isOnScreen: isOnScreen,
                        incomingFileRoute: { [route] in route }),
            requestFocus: {}, dismissKeyboard: {})
    }

    /// A given size only reserves the space, so a large file is quick to make.
    private func file(_ name: String, size: Int? = nil) throws -> URL {
        let url = directory.appendingPathComponent(name)
        try Data(name.utf8).write(to: url)
        if let size {
            let handle = try FileHandle(forWritingTo: url)
            try handle.truncate(atOffset: UInt64(size))
            try handle.close()
        }
        return url
    }

    private func draft(_ name: String) -> MediaDraftAttachment {
        MediaDraftAttachment(fileName: name, mediaType: "text/plain", data: Data(name.utf8), dim: nil)
    }

    private var names: [String] { composer.mediaDrafts.map(\.fileName) }
    private var notice: String? { toasts.activeToast?.title }

    private func finishPreparing() async throws {
        try await eventually { composer.preparingAttachmentCount == 0 }
    }

    enum Source: CaseIterable { case files, photos }

    @Test(arguments: Source.allCases) func onlyWhatTheMessageHasRoomForIsAdded(from source: Source) async throws {
        let limit = MediaDraftProcessor.maxAttachmentCount
        composer.mediaDrafts = (1..<limit).map { draft("\($0).txt") }
        switch source {
        case .files:
            attachments().addFiles([try file("a.txt"), try file("b.txt")])
        case .photos:
            let photo = UIGraphicsImageRenderer(size: CGSize(width: 4, height: 4)).pngData { $0.fill(CGRect(x: 0, y: 0, width: 4, height: 4)) }
            attachments().addPhotoLibrarySelections(["a", "b"].map {
                PhotoLibrarySelection(data: photo, fileName: "\($0).png", typeIdentifier: UTType.png.identifier)
            })
        }
        try await finishPreparing()

        #expect(names.count == limit)
        #expect(names.last?.hasPrefix("a.") == true)
        #expect(notice == L10n.plural("You can send up to %lld attachments at once", Int64(limit)))
    }

    @Test func aFileThatWouldMakeTheMessageTooLargeIsLeftOut() async throws {
        let almostEverything = try file("first.pdf", size: Int(maxFileMediaCiphertextBytes()) - 500)
        composer.mediaDrafts = [MediaDraftAttachment(
            fileName: "first.pdf", mediaType: "application/pdf",
            data: try Data(contentsOf: almostEverything, options: .alwaysMapped), dim: nil)]
        attachments().addFiles([try file("large.txt", size: 600), try file("small.txt")])
        try await finishPreparing()

        #expect(names == ["first.pdf", "small.txt"])
        #expect(notice == L10n.string("Couldn't add attachment"))
    }

    @Test func onlyTheFirstAudioFileIsAdded() async throws {
        attachments().addFiles([try file("one.m4a"), try file("two.m4a"), try file("notes.txt")])
        try await finishPreparing()

        #expect(names == ["one.m4a", "notes.txt"])
        #expect(notice == L10n.string("A message can carry one audio file, so only the first was added"))
    }

    /// Ending the edit restores the attachments from before it.
    @Test func anAttachmentThatFinishesDuringAnEditIsRefused() async throws {
        attachments().addFiles([try file("notes.txt")])
        composer.editSession = .init(
            message: message(id: hex("01")), preservedDraft: "", preservedMediaDrafts: [],
            preservedMentionState: ComposerMentionDraftState(draft: "", selectedMentions: []),
            preservedReplyTargetMessageIdHex: nil)
        try await finishPreparing()

        #expect(names.isEmpty)
        #expect(notice == L10n.string("Couldn't add attachment"))
    }

    @Test func aPickerOpensOnlyWhenTheMessageCanTakeMore() {
        attachments(admitsAttachments: { false }).openPhotoLibrary()
        #expect(!composer.showPhotoLibraryPicker)
        #expect(notice == nil)

        attachments(takesMedia: { false }).openPhotoLibrary()
        #expect(!composer.showPhotoLibraryPicker)
        #expect(notice == L10n.string("Media is not available in this group"))

        attachments().openPhotoLibrary()
        #expect(composer.showPhotoLibraryPicker)
    }

    @Test func aPasteStopsWhenTheChatCloses() async throws {
        let item = ComposerPastedFileItem(
            provider: try #require(NSItemProvider(contentsOf: try file("report.pdf"))),
            classification: .supportedFile(typeIdentifier: UTType.pdf.identifier, kind: .document),
            suggestedName: "report.pdf")
        var isOnScreen = true
        let attachments = attachments(isOnScreen: { isOnScreen })
        attachments.pasteFiles([item])
        isOnScreen = false
        try await finishPreparing()
        #expect(names.isEmpty)

        isOnScreen = true
        attachments.pasteFiles([item])
        try await finishPreparing()
        #expect(names == ["report.pdf"])
        #expect(composer.pasteFileTasks.isEmpty)
    }

    @Test func filesSharedIntoTheAppWaitForTheComposer() async throws {
        let files = [try file("one.txt"), try file("two.txt")]
        navigation.returnIncomingFiles(files, to: route)
        composer.didRestorePersistedDraft = false
        #expect(!attachments().acceptsIncomingFiles)
        composer.didRestorePersistedDraft = true
        #expect(!attachments(isOnScreen: { false }).acceptsIncomingFiles)
        #expect(attachments().acceptsIncomingFiles)

        attachments().attachIncomingFiles()
        try await eventually { files.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) } }
        #expect(names == ["one.txt", "two.txt"])
        #expect(!navigation.hasIncomingFiles(for: route))
    }

    @Test func sharedFilesTheChatDidNotGetToAreKept() async throws {
        let files = [try file("one.txt"), try file("two.txt")]
        navigation.returnIncomingFiles(files, to: route)
        // The chat leaves the screen once it has the first file.
        attachments(isOnScreen: { [composer] in composer.mediaDrafts.isEmpty }).attachIncomingFiles()
        try await eventually { navigation.hasIncomingFiles(for: route) }

        #expect(names == ["one.txt"])
        #expect(navigation.takeIncomingFiles(for: route) == [files[1]])
        #expect(FileManager.default.fileExists(atPath: files[1].path))
    }
}
