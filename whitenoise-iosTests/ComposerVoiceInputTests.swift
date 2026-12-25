import Foundation
import Testing
@testable import whitenoise_ios

/// What happens to a finished recording or dictation. `VoiceMessageRecorderLifecycleTests`
/// and `ComposerDictationTests` cover the hold itself.
@MainActor
final class ComposerVoiceInputTests {
    private let composer = ConversationComposerState()
    private let toasts = ToastState()
    private var origin = VoiceRecordingPreparationOrigin(accountRef: "me", groupIdHex: hex("aa"), runtimeGeneration: 1)
    /// The text and the attachments of each send.
    private var sends: [(text: String, attachments: Int)] = []

    init() {
        // A notice then stays until the next one.
        toasts.setVisible(false)
        composer.didRestorePersistedDraft = true
    }

    private var voiceInput: ComposerVoiceInput {
        ComposerVoiceInput(
            composer: composer, toasts: toasts,
            attachments: ComposerAttachments(
                composer: composer, toasts: toasts, analytics: ProductAnalyticsRecorder(), navigation: NavigationState(),
                chat: .init(takesMedia: { true }, admitsAttachments: { true }, isOnScreen: { true },
                            incomingFileRoute: { nil }),
                requestFocus: {}, dismissKeyboard: {}),
            voicePlayback: ConversationVoicePlaybackCoordinator(),
            origin: { self.origin }, replyTargetMessageIdHex: { nil },
            send: {
                // Send refuses while an attachment is being prepared.
                #expect(self.composer.preparingAttachmentCount == 0)
                self.sends.append((self.composer.draft, self.composer.mediaDrafts.count))
            },
            dismissKeyboard: {})
    }

    private var notice: String? { toasts.activeToast?.title }

    /// Finishes a recording that began with the composer as it is now.
    private func record(sendsWhenReady: Bool, meanwhile: () -> Void = {}) async throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).m4a")
        try Data("voice".utf8).write(to: url)
        composer.voiceBaseline = ComposerHoldSnapshot(
            draft: composer.draft, attachmentIDs: composer.mediaDrafts.map(\.id), replyTargetMessageIdHex: nil)
        voiceInput.addRecording(
            VoiceRecordingResult(url: url, fileName: "voice.m4a", durationSeconds: 2, waveformSamples: [0.2]),
            sendsWhenReady: sendsWhenReady)
        meanwhile()
        try await eventually { composer.preparingAttachmentCount == 0 && composer.voicePreparationTask == nil }
        #expect(!FileManager.default.fileExists(atPath: url.path))
    }

    @Test func aRecordingToSendIsSentUnlessTheComposerChanged() async throws {
        try await record(sendsWhenReady: true)
        #expect(sends.map(\.attachments) == [1])

        composer.mediaDrafts = []
        try await record(sendsWhenReady: true) { composer.draft = "Typed meanwhile" }
        #expect(sends.count == 1)
        #expect(composer.mediaDrafts.count == 1)
        #expect(composer.draft == "Typed meanwhile")
    }

    @Test func aRecordingToReviewIsNotSent() async throws {
        try await record(sendsWhenReady: false)
        #expect(sends.isEmpty)
        #expect(composer.mediaDrafts.count == 1)
    }

    @Test(arguments: [
        VoiceRecordingPreparationOrigin(accountRef: "another", groupIdHex: hex("aa"), runtimeGeneration: 1),
        VoiceRecordingPreparationOrigin(accountRef: "me", groupIdHex: hex("bb"), runtimeGeneration: 1),
    ])
    func aRecordingIsDroppedOnceItsProfileOrChatIsGone(_ other: VoiceRecordingPreparationOrigin) async throws {
        try await record(sendsWhenReady: true) { origin = other }
        #expect(sends.isEmpty)
        #expect(composer.mediaDrafts.isEmpty)
    }

    @Test func dictatedTextIsSentAtOnceUnlessAttachmentsArePreparing() {
        func dictate(_ text: String) {
            composer.dictationBaseline = ComposerHoldSnapshot(draft: composer.draft, attachmentIDs: [], replyTargetMessageIdHex: nil)
            voiceInput.finishDictation(DictationResult(text: text, isComplete: true))
        }
        dictate("Hello")
        #expect(sends.map(\.text) == ["Hello"])

        let finishPreparing = composer.beginAttachmentPreparation()
        defer { finishPreparing() }
        dictate("there")
        #expect(sends.count == 1)
        #expect(composer.draft == "Hello there")
        #expect(notice == L10n.string("Message not sent yet"))
    }

    @available(iOS 26.0, *)
    @Test func dictationAndRecordingDoNotListenTogether() throws {
        composer.dictationPreferences = ComposerDictationPreferenceStore(defaults: try #require(UserDefaults(suiteName: UUID().uuidString)))
        composer.dictation = ComposerDictationController(engine: DictationEngine { _, _ in
            DictationSession(finish: { DictationResult(text: "", isComplete: true) }, cancel: {})
        })
        voiceInput.beginPress()
        #expect(composer.voiceRecorder.isActive)
        let dictation = try #require(voiceInput.dictationBinding)
        dictation.onBegin(nil, false)
        #expect(!composer.dictation.isActive)

        voiceInput.cancelRecording()
        dictation.onBegin(nil, false)
        #expect(composer.dictation.isActive)
        voiceInput.beginPress()
        #expect(!composer.voiceRecorder.isActive)
        composer.dictation.cancel()
    }
}
