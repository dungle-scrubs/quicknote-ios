import Core
import Foundation

extension RecorderCore {
    func send(_ command: RecorderCommand, state: RecorderState) -> RecorderReaction {
        send(command, state: state, eventRecordingID: state.phase.recordingID)
    }
}
