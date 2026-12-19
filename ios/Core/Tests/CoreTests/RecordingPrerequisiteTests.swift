import Core
import Foundation
import Testing

@Suite struct RecordingPrerequisiteTests {
    private let requestID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
    @Test func identicalInputsProduceIdenticalStartDecisions() {
        let core = RecorderCore()
        #expect(core.send(.start(recordingID: requestID), state: .idle) == core.send(.start(recordingID: requestID), state: .idle))
    }

    @Test func oldOrMissingEventIdentityCannotEndCurrentRecording() {
        let newID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
        let state = RecorderState(phase: .recording(id: newID, startedAt: .now, activity: .active))
        for eventID in [requestID, nil] {
            let reaction = RecorderCore().send(.recorderStoppedItself, state: state, eventRecordingID: eventID)
            #expect(reaction.state == state)
            #expect(reaction.effects.isEmpty)
            #expect(reaction.ignored != nil)
        }
        let accepted = RecorderCore().send(.recorderStoppedItself, state: state, eventRecordingID: newID)
        #expect(accepted.state.phase == .idle)
        #expect(accepted.effects == [.endLiveActivity(recordingID: newID, ending: .immediate), .disarmSafetyCutoff(recordingID: newID)])
    }

    @Test func liveActivityIsEstablishedBeforeAudioStarts() {
        let reaction = RecorderCore().send(.start(recordingID: requestID), state: .idle)
        guard case .starting(let id) = reaction.state.phase else {
            Issue.record("Expected preparation, not recording")
            return
        }
        #expect(reaction.effects == [.startLiveActivity(recordingID: id)])
    }
}
