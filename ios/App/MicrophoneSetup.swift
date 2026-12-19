import AVFAudio
import Core
import UIKit

extension SystemAudioRecorder {
    static func setupMicrophone() async -> Result<Void, RecordingFailure> {
        #if targetEnvironment(simulator)
        return .failure(.simulatorRecordingDisabled)
        #else
        guard UIApplication.shared.applicationState == .active else {
            return .failure(.recorderStartFailed("Open the app in the foreground to set up microphone permission"))
        }
        guard await AVAudioApplication.requestRecordPermission() else { return .failure(.microphoneDenied) }
        return .success(())
        #endif
    }
}
