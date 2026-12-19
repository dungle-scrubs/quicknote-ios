import Core
import Foundation
import Testing

/// Behavior tests for the recording-state core, driven only through the
/// public `RecorderCore.send` interface. All expectations are independent
/// expected outcomes (exact effect lists, exact phases, surfaced errors);
/// none are computed by reimplementing the reducer. Every effect-list
/// assertion is exact, so a skipped or duplicated effect fails the test, and
/// every failure path asserts the error is surfaced rather than swallowed.
@Suite struct RecorderCoreTests {
    private let requestID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))

    private let cutoff = Duration.seconds(120)
    private let startedAt = ContinuousClock().now

    private func core() -> RecorderCore {
        RecorderCore()
    }

    private func started(
        id: UUID, activity: ActivityStatus = .active,
        startedAt: ContinuousClock.Instant? = nil
    ) -> RecorderState {
        RecorderState(
            phase: .recording(
                id: id,
                startedAt: startedAt ?? self.startedAt,
                activity: activity
            )
        )
    }

    private func stopping(
        id: UUID, activity: ActivityStatus, reason: StopReason,
        startedAt: ContinuousClock.Instant? = nil
    ) -> RecorderState {
        RecorderState(
            phase: .stopping(
                id: id,
                startedAt: startedAt ?? self.startedAt,
                activity: activity,
                reason: reason
            )
        )
    }

    private func extractRecordingID(_ reaction: RecorderReaction) -> UUID? {
        switch reaction.state.phase {
        case .starting(let id), .startingRecorder(let id), .recording(let id, _, _), .stopping(let id, _, _, _):
            return id
        case .idle:
            return nil
        }
    }

    // MARK: - Start

    @Test func startFromIdleEmitsExactlyOneStartEffect() {
        let reaction = core().send(.start(recordingID: requestID), state: .idle)

        guard let id = extractRecordingID(reaction) else {
            Issue.record("expected .starting, got \(reaction.state.phase)")
            return
        }
        #expect(reaction.state.phase == .starting(id: id))
        #expect(reaction.effects == [.startLiveActivity(recordingID: id)])
        #expect(reaction.ignored == nil)
        #expect(reaction.state.lastError == nil)
    }

    @Test func duplicateStartWhileStartingEmitsNoSecondEffect() {
        let first = core().send(.start(recordingID: requestID), state: .idle)
        let second = core().send(.start(recordingID: requestID), state: first.state)

        #expect(second.effects.isEmpty)
        #expect(second.state.phase == first.state.phase)
        #expect(second.ignored != nil)
    }

    @Test func startWhileRecordingIsIgnored() {
        let id = UUID()
        let state = started(id: id)
        let reaction = core().send(.start(recordingID: requestID), state: state)

        #expect(reaction.effects.isEmpty)
        #expect(reaction.state.phase == state.phase)
        #expect(reaction.ignored != nil)
    }

    @Test func startFailureSurfacesErrorAndReturnsToIdleWithNoCleanup() {
        // Nothing was armed yet, so a failed start must not emit stop or
        // cleanup effects.
        let begin = core().send(.start(recordingID: requestID), state: .idle)
        let reaction = core().send(.startFailed(.microphoneDenied), state: begin.state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == .microphoneDenied)
        #expect(reaction.effects.isEmpty)
        #expect(reaction.ignored == nil)
    }

    @Test func startFailureThenSuccessfulRestartUsesFreshRecording() {
        let failed = core().send(.start(recordingID: requestID), state: .idle)
        let afterFailure = core().send(.startFailed(.recorderStartFailed("boom")), state: failed.state)
        let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
        let restarted = core().send(.start(recordingID: secondID), state: afterFailure.state)
        let prepared = core().send(.liveActivityStarted, state: restarted.state)
        let recording = core().send(.startSucceeded(startedAt: startedAt), state: prepared.state)

        guard case .starting(let oldID) = failed.state.phase,
              case .starting(let newID) = restarted.state.phase else {
            Issue.record("setup failed")
            return
        }
        #expect(newID != oldID)
        #expect(recording.state.lastError == nil)
        #expect(
            recording.state.phase
                == .recording(id: newID, startedAt: startedAt, activity: .active)
        )
    }

    // MARK: - Start success, Live Activity, safety cutoff arming

    @Test func startSuccessStartsActivityAndArmsCutoffExactlyOnce() {
        let begin = core().send(.start(recordingID: requestID), state: .idle)
        guard case .starting(let id) = begin.state.phase else {
            Issue.record("setup failed")
            return
        }
        let prepared = core().send(.liveActivityStarted, state: begin.state)
        #expect(prepared.effects == [.startRecorder(recordingID: id, cutoff: cutoff)])
        let reaction = core().send(.startSucceeded(startedAt: startedAt), state: prepared.state)

        #expect(reaction.state.phase == .recording(id: id, startedAt: startedAt, activity: .active))
        #expect(reaction.state.lastError == nil)
        #expect(reaction.effects == [.armSafetyCutoff(recordingID: id, after: cutoff)])
    }

    @Test func activityConfirmationActivatesWithoutExtraEffects() {
        let id = UUID()
        let state = started(id: id, activity: .pending)
        let reaction = core().send(.liveActivityStarted, state: state)

        #expect(
            reaction.state.phase == .recording(id: id, startedAt: startedAt, activity: .active)
        )
        #expect(reaction.effects.isEmpty)
        #expect(reaction.ignored == nil)
    }

    @Test func activityFailureFailsClosedByStoppingRecording() {
        let id = UUID()
        let state = started(id: id, activity: .pending)
        let reaction = core().send(
            .liveActivityStartFailed(.liveActivityUnavailable("disabled")),
            state: state
        )

        #expect(
            reaction.state.phase
                == .stopping(id: id, startedAt: startedAt, activity: .pending, reason: .liveActivityFailed)
        )
        #expect(reaction.state.lastError == .liveActivityUnavailable("disabled"))
        #expect(reaction.effects == [.stopRecorder(recordingID: id, disposition: .keep)])
    }

    // MARK: - Stop

    @Test func userStopEmitsExactlyOneStopEffect() {
        let id = UUID()
        let state = started(id: id)
        let reaction = core().send(.stop, state: state)

        #expect(
            reaction.state.phase
                == .stopping(id: id, startedAt: startedAt, activity: .active, reason: .userRequest)
        )
        #expect(reaction.effects == [.stopRecorder(recordingID: id, disposition: .keep)])
    }

    /// The reducer decides what happens to the capture from the stop reason,
    /// and the stop effect carries the decision: only the no-speech rule
    /// discards, every other reason keeps.
    @Test func theStopEffectCarriesTheCaptureDispositionDecidedFromTheReason() {
        let cases: [(command: RecorderCommand, reason: StopReason, disposition: CaptureDisposition)] = [
            (.stop, .userRequest, .keep),
            (.safetyCutoffReached, .safetyCutoff, .keep),
            (.autoStopReached(.pauseAfterSpeech), .autoStop(.pauseAfterSpeech), .keep),
            (.autoStopReached(.noSpeech), .autoStop(.noSpeech), .discard),
        ]
        for testCase in cases {
            let id = UUID()
            let reaction = core().send(testCase.command, state: started(id: id))

            #expect(
                reaction.state.phase
                    == .stopping(id: id, startedAt: startedAt, activity: .active, reason: testCase.reason)
            )
            #expect(reaction.effects == [.stopRecorder(recordingID: id, disposition: testCase.disposition)])
        }
    }

    @Test func duplicateStopWhileStoppingIsIgnored() {
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .userRequest)
        let reaction = core().send(.stop, state: state)

        #expect(reaction.effects.isEmpty)
        #expect(reaction.state.phase == state.phase)
        #expect(reaction.ignored != nil)
    }

    @Test func stopWhileIdleIsIgnored() {
        let reaction = core().send(.stop, state: .idle)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.effects.isEmpty)
        #expect(reaction.ignored != nil)
    }

    @Test func stopSuccessEndsActiveActivityAndDisarmsCutoff() {
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .userRequest)
        let reaction = core().send(.stopSucceeded, state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == nil)
        #expect(reaction.effects == [
            .endLiveActivity(recordingID: id, ending: .immediate),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    @Test func stopSuccessWithoutStartedActivitySkipsEndAndStillDisarms() {
        // Activity still .pending when the recorder stopped: ending a Live
        // Activity that never started would be a phantom effect, but the
        // cutoff must still be disarmed.
        let id = UUID()
        let state = stopping(id: id, activity: .pending, reason: .safetyCutoff)
        let reaction = core().send(.stopSucceeded, state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.effects == [.disarmSafetyCutoff(recordingID: id)])
    }

    @Test func stopFailureReturnsToRecordingWithSameIdentityAndSurfacesError() {
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .userRequest)
        let reaction = core().send(.stopFailed(.recorderStopFailed("busy")), state: state)

        #expect(
            reaction.state.phase
                == .recording(id: id, startedAt: startedAt, activity: .active)
        )
        #expect(reaction.state.lastError == .recorderStopFailed("busy"))
        // Recording continues, so no cleanup effects: ending the activity or
        // disarming the cutoff here would abandon a live recording.
        #expect(reaction.effects.isEmpty)
    }

    // MARK: - Safety cutoff

    @Test func safetyCutoffStopsRecording() {
        let id = UUID()
        let state = started(id: id)
        let reaction = core().send(.safetyCutoffReached, state: state)

        #expect(
            reaction.state.phase
                == .stopping(id: id, startedAt: startedAt, activity: .active, reason: .safetyCutoff)
        )
        #expect(reaction.effects == [.stopRecorder(recordingID: id, disposition: .keep)])
    }

    @Test func safetyCutoffWhileIdleIsIgnored() {
        let reaction = core().send(.safetyCutoffReached, state: .idle)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.effects.isEmpty)
        #expect(reaction.ignored != nil)
    }

    @Test func safetyCutoffWhileStoppingIsIgnored() {
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .userRequest)
        let reaction = core().send(.safetyCutoffReached, state: state)

        #expect(reaction.state.phase == state.phase)
        #expect(reaction.effects.isEmpty)
        #expect(reaction.ignored != nil)
    }

    // MARK: - Auto-stop

    @Test func autoStopStopsRecordingCarryingItsCause() {
        let id = UUID()
        let state = started(id: id)
        let reaction = core().send(.autoStopReached(.pauseAfterSpeech), state: state)

        #expect(
            reaction.state.phase
                == .stopping(id: id, startedAt: startedAt, activity: .active, reason: .autoStop(.pauseAfterSpeech))
        )
        #expect(reaction.state.lastError == nil)
        #expect(reaction.effects == [.stopRecorder(recordingID: id, disposition: .keep)])
    }

    @Test func autoStopIsIgnoredInEveryOtherPhase() {
        let phases: [RecorderState.Phase] = [
            .idle,
            .starting(id: requestID),
            .startingRecorder(id: requestID),
            .stopping(id: requestID, startedAt: startedAt, activity: .active, reason: .userRequest),
        ]
        for phase in phases {
            let reaction = core().send(.autoStopReached(.noSpeech), state: RecorderState(phase: phase))

            #expect(reaction.state.phase == phase)
            #expect(reaction.effects.isEmpty)
            #expect(reaction.ignored != nil)
        }
    }

    @Test func autoStopAfterSpeechEndsTheActivityAsDoneTalking() {
        // A stop whose reason is a pause after speech ends the banner as
        // done talking: the owner sees the note ended by itself.
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .autoStop(.pauseAfterSpeech))
        let reaction = core().send(.stopSucceeded, state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == nil)
        #expect(reaction.effects == [
            .endLiveActivity(recordingID: id, ending: .doneTalking),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    @Test func failedStopAfterSpeechEndsTheActivityImmediately() {
        // A stop that ends with a failure never says done talking, whatever
        // the reason: the note did not end cleanly by itself, so the banner
        // goes away at once. A successful stop from the same state still
        // ends it as done talking, as the test above pins.
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .autoStop(.pauseAfterSpeech))
        let reaction = core().send(.stopEndedWithFailure(.recorderStopFailed("write failed")), state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == .recorderStopFailed("write failed"))
        #expect(reaction.effects == [
            .endLiveActivity(recordingID: id, ending: .immediate),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    /// A cutoff still ends the banner at once, while a no-speech stop ends
    /// it on the nothing-heard status, held by its dismissal delay.
    @Test func cutoffEndsImmediatelyWhileNoSpeechEndsNothingHeard() {
        let id = UUID()
        let cutoff = stopping(id: id, activity: .active, reason: .safetyCutoff)
        #expect(core().send(.stopSucceeded, state: cutoff).effects == [
            .endLiveActivity(recordingID: id, ending: .immediate),
            .disarmSafetyCutoff(recordingID: id),
        ])

        let noSpeech = stopping(id: id, activity: .active, reason: .autoStop(.noSpeech))
        #expect(core().send(.stopSucceeded, state: noSpeech).effects == [
            .endLiveActivity(recordingID: id, ending: .nothingHeard),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    // MARK: - Recorder-side termination

    @Test func recorderStoppedItselfCleansUpWithoutDuplicateStop() {
        // The recorder already stopped itself; emitting .stopRecorder here
        // would duplicate the stop, so cleanup must not include it.
        let id = UUID()
        let state = started(id: id)
        let reaction = core().send(.recorderStoppedItself, state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == nil)
        #expect(reaction.effects == [
            .endLiveActivity(recordingID: id, ending: .immediate),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    @Test func recorderStoppedItselfWithoutActivityOnlyDisarms() {
        let id = UUID()
        let state = started(id: id, activity: .pending)
        let reaction = core().send(.recorderStoppedItself, state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.effects == [.disarmSafetyCutoff(recordingID: id)])
    }

    @Test func recordingFailedFromRecordingSurfacesErrorAndCleansUp() {
        let id = UUID()
        let state = started(id: id)
        let reaction = core().send(.recordingFailed(.recordingInterrupted("call")), state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == .recordingInterrupted("call"))
        #expect(reaction.effects == [
            .endLiveActivity(recordingID: id, ending: .immediate),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    @Test func recordingFailedWhileStoppingResolvesToIdle() {
        let id = UUID()
        let state = stopping(id: id, activity: .active, reason: .userRequest)
        let reaction = core().send(.recordingFailed(.recordingInterrupted("reset")), state: state)

        #expect(reaction.state.phase == .idle)
        #expect(reaction.state.lastError == .recordingInterrupted("reset"))
        #expect(reaction.effects == [
            .endLiveActivity(recordingID: id, ending: .immediate),
            .disarmSafetyCutoff(recordingID: id),
        ])
    }

    // MARK: - Configuration and error clearing

    @Test func customCutoffFlowsIntoEffects() {
        let shortCore = RecorderCore(safetyCutoff: .seconds(5))
        let begin = shortCore.send(.start(recordingID: requestID), state: .idle)
        let prepared = shortCore.send(.liveActivityStarted, state: begin.state)
        let reaction = shortCore.send(.startSucceeded(startedAt: startedAt), state: prepared.state)

        guard let id = extractRecordingID(reaction) else {
            Issue.record("expected a recording phase, got \(reaction.state.phase)")
            return
        }
        #expect(prepared.effects == [.startRecorder(recordingID: id, cutoff: .seconds(5))])
        #expect(reaction.effects == [.armSafetyCutoff(recordingID: id, after: .seconds(5))])
    }

    @Test func lastErrorClearsOnNextSuccessfulStart() {
        let afterFailure = RecorderState(phase: .idle, lastError: .microphoneDenied)
        let begin = core().send(.start(recordingID: requestID), state: afterFailure)
        let prepared = core().send(.liveActivityStarted, state: begin.state)
        let reaction = core().send(.startSucceeded(startedAt: startedAt), state: prepared.state)

        #expect(reaction.state.lastError == nil)
    }

    // MARK: - Full-session scripts (aggregate effect totals)

    /// Feeds a scripted command sequence and returns the final state plus
    /// every emitted effect, simulating an engine that performs each effect
    /// and reports the scripted result back as the next command.
    private func run(
        _ commands: [RecorderCommand], core subject: RecorderCore = RecorderCore()
    ) -> (RecorderState, [RecorderEffect]) {
        var state = RecorderState.idle
        var effects: [RecorderEffect] = []
        for command in commands {
            let reaction = subject.send(command, state: state)
            state = reaction.state
            effects.append(contentsOf: reaction.effects)
        }
        return (state, effects)
    }

    private func occurrences(
        _ effects: [RecorderEffect], _ match: @Sendable (RecorderEffect) -> Bool
    ) -> Int {
        effects.filter(match).count
    }

    @Test func manualSessionEmitsEachEffectExactlyOnce() {
        let (state, effects) = run([
            .start(recordingID: requestID),
            .liveActivityStarted,
            .startSucceeded(startedAt: startedAt),
            .stop,
            .stopSucceeded,
        ])

        #expect(state.phase == .idle)
        #expect(occurrences(effects) { if case .startRecorder = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .stopRecorder = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .startLiveActivity = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .endLiveActivity = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .armSafetyCutoff = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .disarmSafetyCutoff = $0 { true } else { false } } == 1)
        #expect(effects.count == 6)
    }

    @Test func cutoffTerminatedSessionAlsoBalancesEffects() {
        let (state, effects) = run([
            .start(recordingID: requestID),
            .liveActivityStarted,
            .startSucceeded(startedAt: startedAt),
            .safetyCutoffReached,
            .stopSucceeded,
        ])

        #expect(state.phase == .idle)
        #expect(effects.count == 6)
        #expect(occurrences(effects) { if case .stopRecorder = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .endLiveActivity = $0 { true } else { false } } == 1)
        #expect(occurrences(effects) { if case .disarmSafetyCutoff = $0 { true } else { false } } == 1)
    }

    @Test func duplicateRequestsInScriptDoNotDuplicateEffects() {
        let (state, effects) = run([
            .start(recordingID: requestID),
            .start(recordingID: requestID),                       // duplicate while starting
            .liveActivityStarted,
            .startSucceeded(startedAt: startedAt),
            .stop,
            .stop,                        // duplicate while stopping
            .stopSucceeded,
            .stop,                        // stale stop while idle
        ])

        #expect(state.phase == .idle)
        #expect(effects.count == 6)
    }
}
