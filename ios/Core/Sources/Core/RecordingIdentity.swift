import Foundation

extension RecorderCommand {
    var isSessionEvent: Bool {
        switch self {
        case .start, .stop, .recoveredInterruption: false
        case .startSucceeded, .startFailed, .stopSucceeded, .stopEndedWithFailure, .stopFailed,
             .liveActivityStarted, .liveActivityStartFailed, .safetyCutoffReached, .autoStopReached,
             .recorderStoppedItself, .recordingFailed: true
        }
    }
}

extension RecorderEffect {
    var recordingID: UUID {
        switch self {
        case .startRecorder(let id, _), .stopRecorder(let id, _), .startLiveActivity(let id),
             .endLiveActivity(let id, _), .armSafetyCutoff(let id, _), .disarmSafetyCutoff(let id): id
        }
    }
}
