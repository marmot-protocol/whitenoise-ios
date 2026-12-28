@testable import whitenoise_ios
import AVFoundation
import Foundation

/// Records the audio-session calls made through `VoiceAudioSession`.
final class AudioSessionSpy: VoiceAudioSessionConfiguring {
    private(set) var categoryCalls: [(category: AVAudioSession.Category, mode: AVAudioSession.Mode, options: AVAudioSession.CategoryOptions)] = []
    private(set) var activeCalls: [(active: Bool, options: AVAudioSession.SetActiveOptions)] = []

    func setCategory(
        _ category: AVAudioSession.Category,
        mode: AVAudioSession.Mode,
        options: AVAudioSession.CategoryOptions
    ) throws {
        categoryCalls.append((category, mode, options))
    }

    func setActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
        activeCalls.append((active, options))
    }
}

extension VoiceMessageRecorder {
    /// A recorder that leaves the audio session and the screen alone.
    static func test(
        audioSession: VoiceAudioSessionConfiguring = AudioSessionSpy(),
        microphone: VoiceRecordingMicrophone,
        keepScreenOn: @escaping @MainActor (Bool) -> Void = { _ in }
    ) -> VoiceMessageRecorder {
        VoiceMessageRecorder(
            audioSession: audioSession, microphone: microphone, keepScreenOn: keepScreenOn,
            directory: FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString))
    }
}

/// A microphone that grants permission and "records" silence without touching
/// the device, counting how often a recording is stopped.
@MainActor
final class VoiceRecordingMicrophoneDouble {
    private(set) var stops = 0
    var elapsedSeconds: TimeInterval = 0
    /// iOS can stop a recording without telling the recorder.
    var isRecording = true

    var microphone: VoiceRecordingMicrophone {
        VoiceRecordingMicrophone(
            requestPermission: { true },
            startRecording: { [self] _ in
                VoiceRecordingTake(
                    isRecording: { self.isRecording },
                    meter: { (self.elapsedSeconds, -160) },
                    currentTime: { self.elapsedSeconds },
                    stop: { self.stops += 1 }
                )
            }
        )
    }
}
