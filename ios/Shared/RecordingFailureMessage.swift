import Core

extension RecordingFailure {
    var userMessage: String {
        switch self {
        case .microphoneDenied:
            "Microphone permission was denied. Enable it in Settings to record."
        case .simulatorRecordingDisabled:
            "Recording is disabled in the simulator; this probe records on a real device only."
        case .audioSessionSetupFailed(let detail):
            "Could not set up the audio session: \(detail)"
        case .recorderStartFailed(let detail):
            "Starting the recorder failed: \(detail)"
        case .recorderStopFailed(let detail):
            "Recorder cleanup failed: \(detail). Check the status above before retrying."
        case .storageUnavailable(let detail):
            "Local storage for the recording is unavailable: \(detail)"
        case .liveActivityUnavailable(let detail):
            "The required Live Activity is unavailable: \(detail). No new recording can start without it."
        case .recordingInterrupted(let detail):
            "Recording was interrupted: \(detail)"
        }
    }
}
