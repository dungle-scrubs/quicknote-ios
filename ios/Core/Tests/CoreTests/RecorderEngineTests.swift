import Core
import Foundation
import Synchronization
import Testing

private let firstID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1))
private let secondID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 2))
private let thirdID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 3))

private final class Identifiers: Sendable {
    let remaining = Mutex([firstID, secondID, thirdID])
    func next() -> UUID {
        remaining.withLock {
            guard !$0.isEmpty else {
                Issue.record("Unexpected third recording start")
                return firstID
            }
            return $0.removeFirst()
        }
    }
}

private actor Gate {
    var opened = false
    var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        for waiter in waiters { waiter.resume() }
        waiters.removeAll()
    }
}

private actor Trace {
    var events: [String] = []
    func append(_ event: String) { events.append(event) }
}

private actor FakeRecorder: RecorderEffecting {
    let trace: Trace
    let startEntered = Gate()
    let startRelease: Gate?
    var startFailure: RecordingFailure?
    var stopFailure: RecordingFailure?
    var starts: [UUID] = []
    var stops: [UUID] = []
    var dispositions: [CaptureDisposition] = []
    var callbacks: [UUID: @Sendable (RecordingFailure?) async -> Void] = [:]
    var autoStopCallbacks: [UUID: @Sendable (AutoStopCause) async -> Void] = [:]

    init(trace: Trace, startFailure: RecordingFailure? = nil, stopFailure: RecordingFailure? = nil, startRelease: Gate? = nil) {
        self.trace = trace
        self.startFailure = startFailure
        self.stopFailure = stopFailure
        self.startRelease = startRelease
    }

    func start(recordingID: UUID, cutoff: Duration, onEnd: @escaping @Sendable (RecordingFailure?) async -> Void, onAutoStop: @escaping @Sendable (AutoStopCause) async -> Void) async -> Result<ContinuousClock.Instant, RecordingFailure> {
        starts.append(recordingID)
        callbacks[recordingID] = onEnd
        autoStopCallbacks[recordingID] = onAutoStop
        await trace.append("audio start")
        await startEntered.open()
        if let startRelease { await startRelease.wait() }
        if let startFailure { return .failure(startFailure) }
        return .success(.now)
    }

    func stop(recordingID: UUID, disposition: CaptureDisposition) async -> RecorderStopResult {
        stops.append(recordingID)
        dispositions.append(disposition)
        await trace.append("audio stop")
        return stopFailure.map(RecorderStopResult.stillRecording) ?? .stopped
    }

    func signalEnd(_ id: UUID, failure: RecordingFailure? = nil) async {
        guard let callback = callbacks[id] else { Issue.record("Missing recorder callback"); return }
        await callback(failure)
    }
    func signalAutoStop(_ id: UUID, cause: AutoStopCause) async {
        guard let callback = autoStopCallbacks[id] else { Issue.record("Missing recorder auto-stop callback"); return }
        await callback(cause)
    }
    func allowStop() { stopFailure = nil }
}

private actor FakeActivity: LiveActivityEffecting {
    let trace: Trace
    var failure: RecordingFailure?
    var stale: Bool
    var starts: [UUID] = []
    var ends: [UUID] = []
    var endings: [LiveActivityEnding] = []
    var callbacks: [UUID: @Sendable () async -> Void] = [:]

    init(trace: Trace, failure: RecordingFailure? = nil, stale: Bool = false) {
        self.trace = trace
        self.failure = failure
        self.stale = stale
    }
    func reconcile() async -> Result<Bool, RecordingFailure> {
        await trace.append("reconcile")
        let found = stale
        stale = false
        return .success(found)
    }
    func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure> {
        starts.append(recordingID)
        callbacks[recordingID] = onEnd
        await trace.append("activity start")
        return failure.map(Result.failure) ?? .success(())
    }
    func end(recordingID: UUID, ending: LiveActivityEnding) async {
        ends.append(recordingID)
        endings.append(ending)
        await trace.append("activity end")
    }
    func signalEnd(_ id: UUID) async {
        guard let callback = callbacks[id] else { Issue.record("Missing activity callback"); return }
        await callback()
    }
}

private actor Clock {
    var closed = false
    var gates: [Gate] = []
    var durations: [Duration] = []
    var armWaiters: [(Int, CheckedContinuation<Void, Never>)] = []
    func sleep(_ duration: Duration) async {
        if closed { return }
        let gate = Gate()
        gates.append(gate)
        durations.append(duration)
        let ready = armWaiters.filter { $0.0 <= gates.count }
        armWaiters.removeAll { $0.0 <= gates.count }
        for (_, continuation) in ready { continuation.resume() }
        await gate.wait()
    }
    func waitForArm(_ count: Int = 1) async {
        if gates.count >= count { return }
        await withCheckedContinuation { armWaiters.append((count, $0)) }
    }
    func advance(_ index: Int) async { await gates[index].open() }
    func releaseAll() async {
        closed = true
        for gate in gates { await gate.open() }
    }
}

private struct Fixture {
    let trace: Trace
    let recorder: FakeRecorder
    let activity: FakeActivity
    let clock: Clock
    let engine: RecorderEngine
    init(startFailure: RecordingFailure? = nil, activityFailure: RecordingFailure? = nil, stopFailure: RecordingFailure? = nil, stale: Bool = false, startRelease: Gate? = nil) {
        trace = Trace()
        recorder = FakeRecorder(trace: trace, startFailure: startFailure, stopFailure: stopFailure, startRelease: startRelease)
        activity = FakeActivity(trace: trace, failure: activityFailure, stale: stale)
        clock = Clock()
        let identifiers = Identifiers()
        let clock = clock
        engine = RecorderEngine(recorder: recorder, activity: activity, identifier: { identifiers.next() }, delay: { await clock.sleep($0) })
    }
}

@Suite struct RecorderEngineTests {
    private func observedFailure(_ request: RecordingRequest) async -> RecordingFailure? {
        do { _ = try await request.outcome(); return nil } catch { return error }
    }

    @Test func microphoneDenialReachesTheRequestCaller() async {
        let f = Fixture(startFailure: .microphoneDenied)
        #expect(await observedFailure(f.engine.requestStart()) == .microphoneDenied)
        #expect(await f.recorder.starts == [firstID])
        #expect(await f.activity.ends == [firstID])
        #expect(await f.clock.durations.isEmpty)
    }

    @Test func liveActivityFailureNeverStartsAudioOrArmsCutoff() async {
        let failure = RecordingFailure.liveActivityUnavailable("test")
        let f = Fixture(activityFailure: failure)
        #expect(await observedFailure(f.engine.toggle()) == failure)
        #expect(await f.recorder.starts.isEmpty)
        #expect(await f.recorder.stops.isEmpty)
        #expect(await f.clock.durations.isEmpty)
        #expect(await f.engine.currentState().phase == .idle)
    }

    @Test func manualStartStopUsesOneIndicatedSession() async throws {
        let f = Fixture()
        #expect(try await f.engine.requestStart().outcome() == .started(firstID))
        await f.clock.waitForArm()
        #expect(await f.clock.durations == [.seconds(120)])
        #expect(try await f.engine.requestStop().outcome() == .stopped(firstID))
        #expect(await f.trace.events == ["reconcile", "activity start", "audio start", "audio stop", "activity end"])
        #expect(await f.activity.endings == [.immediate])
        #expect(await f.engine.currentState().phase == .idle)
        await f.clock.releaseAll()
    }

    @Test func stopQueuedDuringSuspendedStartCompletesItsOwnEffects() async throws {
        let release = Gate()
        let f = Fixture(startRelease: release)
        let start = await f.engine.requestStart()
        await f.recorder.startEntered.wait()
        let stop = await f.engine.requestStop()
        #expect(await f.recorder.stops.isEmpty)
        await release.open()
        #expect(try await start.outcome() == .started(firstID))
        #expect(try await stop.outcome() == .stopped(firstID))
        #expect(await f.recorder.starts == [firstID])
        #expect(await f.recorder.stops == [firstID])
        #expect(await f.engine.currentState().phase == .idle)
        await f.clock.releaseAll()
    }

    @Test func duplicateStartsDoNotRetryAFailedSuspendedRequest() async {
        let release = Gate()
        let f = Fixture(startFailure: .microphoneDenied, startRelease: release)
        let first = await f.engine.requestStart()
        await f.recorder.startEntered.wait()
        let duplicate = await f.engine.requestStart()
        await release.open()
        #expect(await observedFailure(first) == .microphoneDenied)
        #expect(await observedFailure(duplicate) == .microphoneDenied)
        #expect(await f.recorder.starts == [firstID])
    }

    @Test func duplicateStartAndStopDoNotDuplicateResources() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        let duplicate = try await f.engine.requestStart().outcome()
        #expect(duplicate == .unchanged(await f.engine.currentState().phase))
        _ = try await f.engine.requestStop().outcome()
        #expect(try await f.engine.requestStop().outcome() == .unchanged(.idle))
        #expect(await f.recorder.starts == [firstID])
        #expect(await f.recorder.stops == [firstID])
        #expect(await f.activity.ends == [firstID])
        await f.clock.releaseAll()
    }

    @Test func stopFailureReachesCallerWithoutRemovingIndication() async throws {
        let failure = RecordingFailure.recorderStopFailed("test")
        let f = Fixture(stopFailure: failure)
        _ = try await f.engine.requestStart().outcome()
        #expect(await observedFailure(f.engine.requestStop()) == failure)
        #expect(await f.engine.currentState().phase.recordingID == firstID)
        #expect(await f.activity.ends.isEmpty)
        await f.recorder.allowStop()
        #expect(try await f.engine.requestStop().outcome() == .stopped(firstID))
        await f.clock.releaseAll()
    }

    @Test func controlledCutoffStopsOnlyItsSession() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        await f.clock.waitForArm()
        let states = await f.engine.stateStream()
        await f.clock.advance(0)
        for await state in states { if state.phase == .idle { break } }
        #expect(await f.recorder.stops == [firstID])
        #expect(await f.activity.ends == [firstID])
    }

    @Test func recorderAutoStopEndsTheRecording() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        await f.recorder.signalAutoStop(firstID, cause: .pauseAfterSpeech)
        #expect(await f.engine.currentState() == RecorderState(phase: .idle))
        #expect(await f.recorder.stops == [firstID])
        #expect(await f.activity.ends == [firstID])
        #expect(await f.activity.endings == [.doneTalking])
        await f.clock.releaseAll()
    }

    /// The engine hands the stop effect's disposition to the recorder, so
    /// the decision the reducer made reaches the outbox: the no-speech auto
    /// stop discards the capture, while a user stop and the
    /// pause-after-speech auto stop keep it.
    @Test func stopDispositionsReachTheRecorder() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        await f.recorder.signalAutoStop(firstID, cause: .noSpeech)
        _ = try await f.engine.requestStart().outcome()
        _ = try await f.engine.requestStop().outcome()
        _ = try await f.engine.requestStart().outcome()
        await f.recorder.signalAutoStop(thirdID, cause: .pauseAfterSpeech)

        #expect(await f.recorder.stops == [firstID, secondID, thirdID])
        #expect(await f.recorder.dispositions == [.discard, .keep, .keep])
        await f.clock.releaseAll()
    }

    @Test func oldCallbacksCannotStopRestartedSession() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        await f.clock.waitForArm()
        _ = try await f.engine.requestStop().outcome()
        _ = try await f.engine.requestStart().outcome()
        await f.clock.waitForArm(2)
        await f.recorder.signalEnd(firstID, failure: .recordingInterrupted("old"))
        await f.activity.signalEnd(firstID)
        await f.clock.advance(0)
        #expect(await f.engine.currentState().phase.recordingID == secondID)
        #expect(await f.recorder.stops == [firstID])
        _ = try await f.engine.requestStop().outcome()
        #expect(await f.recorder.stops == [firstID, secondID])
        await f.clock.releaseAll()
    }

    @Test func recorderSelfStopAndEncodingErrorEndTheOwnedIndication() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        await f.recorder.signalEnd(firstID, failure: .recordingInterrupted("encoding"))
        #expect(await f.engine.currentState() == RecorderState(phase: .idle, lastError: .recordingInterrupted("encoding")))
        #expect(await f.activity.ends == [firstID])
        #expect(await f.recorder.stops.isEmpty)
        await f.clock.releaseAll()
    }

    @Test func dismissedRequiredActivityStopsAudioWithoutRestarting() async throws {
        let f = Fixture()
        _ = try await f.engine.requestStart().outcome()
        await f.activity.signalEnd(firstID)
        #expect(await f.recorder.stops == [firstID])
        #expect(await f.recorder.starts == [firstID])
        #expect(await f.engine.currentState().phase == .idle)
        await f.clock.releaseAll()
    }

    @Test func staleActivityRecoveryFailsClosedThenAllowsExplicitRetry() async throws {
        let f = Fixture(stale: true)
        let failure = await observedFailure(f.engine.toggle())
        guard case .recordingInterrupted = failure else { Issue.record("Expected interruption"); return }
        #expect(await f.recorder.starts.isEmpty)
        #expect(await f.activity.starts.isEmpty)
        #expect(try await f.engine.requestStart().outcome() == .started(secondID))
        _ = try await f.engine.requestStop().outcome()
        await f.clock.releaseAll()
    }
}
