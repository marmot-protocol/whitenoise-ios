import Foundation
import MarmotKit
import Testing
@testable import whitenoise_ios

@MainActor
struct ComposerEditingTests {
    private let composer = ConversationComposerState()
    private let chat = ComposerChatDouble()

    private var editing: ComposerEditing {
        ComposerEditing(composer: composer, chat: { chat }, cancelRecording: {}, requestFocus: {})
    }

    init() {
        composer.draft = "Mine"
        composer.mediaDrafts = [MediaDraftAttachment(
            id: "file", fileName: "file.txt", mediaType: "text/plain", data: Data("file".utf8), dim: nil)]
        chat.restoreReplyTarget(messageIdHex: hex("01"))
    }

    private func expectMyMessageIsBack() {
        #expect(composer.editSession == nil)
        #expect(composer.draft == "Mine")
        #expect(composer.mediaDrafts.map(\.id) == ["file"])
        #expect(chat.replyTargetMessageIdHex == hex("01"))
    }

    @Test func cancellingBringsTheMessageBackAlsoAfterASecondEdit() {
        editing.begin(message(id: hex("02"), plaintext: "Sent"))
        #expect(composer.draft == "Sent")
        #expect(composer.mediaDrafts.isEmpty)
        #expect(chat.replyTargetMessageIdHex == nil)

        editing.begin(message(id: hex("03"), plaintext: "Also sent"))
        #expect(composer.draft == "Also sent")
        editing.cancel()
        expectMyMessageIsBack()
    }

    @Test func onlyAChangedTextIsSavedAndThenTheMessageComesBack() async throws {
        editing.begin(message(id: hex("02"), plaintext: "Sent"))
        #expect(!editing.allowsSubmission)
        editing.save()
        #expect(chat.edits.isEmpty)

        composer.draft = "Corrected"
        #expect(editing.allowsSubmission)
        editing.save()
        #expect(composer.editSaveInFlight)
        try await eventually { !composer.editSaveInFlight }
        #expect(chat.edits == ["Corrected"])
        expectMyMessageIsBack()
    }

    @Test func aRefusedEditStaysInTheComposer() async throws {
        chat.takesEdit = { false }
        editing.begin(message(id: hex("02"), plaintext: "Sent"))
        composer.draft = "Corrected"
        editing.save()
        try await eventually { !composer.editSaveInFlight }
        #expect(composer.editSession != nil)
        #expect(composer.draft == "Corrected")
    }

    @Test func anEditSavedAfterTheNextOneBeganLeavesThatOneAlone() async throws {
        editing.begin(message(id: hex("02"), plaintext: "Sent"))
        composer.draft = "Corrected"
        chat.takesEdit = {
            editing.cancel()
            editing.begin(message(id: hex("03"), plaintext: "Also sent"))
            return true
        }
        editing.save()
        try await eventually { !composer.editSaveInFlight }
        #expect(composer.editSession?.message.messageIdHex == hex("03"))
        #expect(composer.draft == "Also sent")
    }
}
