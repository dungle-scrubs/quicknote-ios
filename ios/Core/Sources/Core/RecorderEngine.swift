import Foundation
import os

public protocol RecorderEffecting: Sendable {
    func start(recordingID: UUID, cutoff: Duration, onEnd: @escaping @Sendable (RecordingFailure?) async -> Void, onAutoStop: @escaping @Sendable (AutoStopCause) async -> Void) async -> Result<ContinuousClock.Instant, RecordingFailure>
    func stop(recordingID: UUID, disposition: CaptureDisposition) async -> RecorderStopResult
}

public enum RecorderStopResult: Sendable {
    case stopped
    case stoppedWithFailure(RecordingFailure)
    case stillRecording(RecordingFailure)
}

public protocol LiveActivityEffecting: Sendable {
    func reconcile() async -> Result<Bool, RecordingFailure>
    func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure>
    func end(recordingID: UUID, ending: LiveActivityEnding) async
}

public enum RecorderOutcome: Equatable, Sendable {
    case started(UUID)
    case stopped(UUID)
    case unchanged(RecorderState.Phase)
}

public actor RecorderEngine {
    private enum Action {
        case start(UUID)
        case stop(UUID?)
        case toggle(UUID)
        case event(UUID, RecorderCommand)
    }

    private struct Request {
        let action: Action
        let result: RecordingRequestResult
    }

    private let core: RecorderCore
    private let recorder: any RecorderEffecting
    private let activity: any LiveActivityEffecting
    private let logger: Logger
    private let identifier: @Sendable () -> UUID
    private let delay: @Sendable (Duration) async throws -> Void
    private var reconciled = false
    private var submittedStartID: UUID?
    private var completedStart: (UUID, Result<RecorderOutcome, RecordingFailure>)?
    private var state = RecorderState.idle
    private var pending: [Request] = []
    private var draining = false
    private var cutoffTask: Task<Void, Never>?
    private var subscribers: [UUID: AsyncStream<RecorderState>.Continuation] = [:]

    public init(
        core: RecorderCore = RecorderCore(),
        recorder: any RecorderEffecting,
        activity: any LiveActivityEffecting,
        identifier: @escaping @Sendable () -> UUID = { UUID() },
        delay: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        logger: Logger = Logger(subsystem: "org.quicknote.capture", category: "engine")
    ) {
        self.core = core
        self.recorder = recorder
        self.activity = activity
        self.logger = logger
        self.identifier = identifier
        self.delay = delay
    }

    /// Submission is immediate. Await the returned request's outcome before reporting success.
    public func requestStart() -> RecordingRequest {
        let id = state.phase.recordingID ?? submittedStartID ?? identifier()
        submittedStartID = id
        return enqueue(.start(id))
    }

    public func requestStop() -> RecordingRequest {
        enqueue(.stop(state.phase.recordingID ?? submittedStartID))
    }

    public func toggle() -> RecordingRequest {
        let id = state.phase.recordingID ?? submittedStartID ?? identifier()
        if case .idle = state.phase { submittedStartID = id }
        return enqueue(.toggle(id))
    }

    public func currentState() -> RecorderState { state }

    /// Yields the current state immediately, then subsequent transitions.
    public func stateStream() -> AsyncStream<RecorderState> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<RecorderState>.makeStream(bufferingPolicy: .bufferingNewest(8))
        subscribers[id] = continuation
        continuation.yield(state)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        return stream
    }

    public func recorderEnded(recordingID: UUID, failure: RecordingFailure? = nil) async {
        let command: RecorderCommand = failure.map(RecorderCommand.recordingFailed) ?? .recorderStoppedItself
        _ = await enqueue(.event(recordingID, command)).result.value()
    }

    private func removeSubscriber(_ id: UUID) { subscribers[id] = nil }

    private func enqueue(_ action: Action) -> RecordingRequest {
        let result = RecordingRequestResult()
        pending.append(Request(action: action, result: result))
        if !draining {
            draining = true
            Task { await self.drain() }
        }
        return RecordingRequest(result: result)
    }

    private func drain() async {
        while !pending.isEmpty {
            let request = pending.removeFirst()
            await request.result.complete(await handle(request.action))
        }
        draining = false
    }

    private func handle(_ action: Action) async -> Result<RecorderOutcome, RecordingFailure> {
        let started = ContinuousClock.now
        logger.info("⬆️ recording request - phase=\(String(describing: self.state.phase), privacy: .public)")
        let result: Result<RecorderOutcome, RecordingFailure>
        switch action {
        case .start(let id):
            result = await start(id: id)
            if submittedStartID == id { submittedStartID = nil }
        case .stop(let id):
            result = await stop(expectedID: id)
        case .toggle(let id):
            if case .idle = state.phase {
                result = await start(id: id)
                if submittedStartID == id { submittedStartID = nil }
            } else {
                result = await stop(expectedID: state.phase.recordingID)
            }
        case .event(let id, let command):
            if state.phase.recordingID == id {
                if let failure = await send(command, eventRecordingID: id) {
                    result = .failure(failure)
                } else {
                    result = .success(.unchanged(state.phase))
                }
            } else {
                result = .success(.unchanged(state.phase))
            }
        }
        logger.info("⬇️ recording request completed - elapsed=\(ContinuousClock.now - started)")
        return result
    }

    private func start(id: UUID) async -> Result<RecorderOutcome, RecordingFailure> {
        guard case .idle = state.phase else { return .success(.unchanged(state.phase)) }
        if let (previousID, previousResult) = completedStart, previousID == id {
            if case .failure = previousResult { return previousResult }
            return .failure(.recordingInterrupted("This start request belongs to an ended session"))
        }
        let result = await begin(id: id)
        completedStart = (id, result)
        return result
    }

    private func begin(id: UUID) async -> Result<RecorderOutcome, RecordingFailure> {
        if !reconciled {
            switch await activity.reconcile() {
            case .failure(let failure):
                _ = await send(.recoveredInterruption(failure))
                return .failure(failure)
            case .success(let foundStale):
                reconciled = true
                if foundStale {
                    let failure = RecordingFailure.recordingInterrupted("Ended a stale probe activity; no recording was adopted. Tap Start again.")
                    _ = await send(.recoveredInterruption(failure))
                    return .failure(failure)
                }
            }
        }
        if let failure = await send(.start(recordingID: id)) { return .failure(failure) }
        guard case .recording(let id, _, _) = state.phase else {
            return .failure(.recorderStartFailed("Start finished without an active recording"))
        }
        return .success(.started(id))
    }

    private func stop(expectedID: UUID?) async -> Result<RecorderOutcome, RecordingFailure> {
        guard case .recording(let id, _, _) = state.phase, id == expectedID else {
            return .success(.unchanged(state.phase))
        }
        if let failure = await send(.stop) { return .failure(failure) }
        return .success(.stopped(id))
    }

    private func send(_ command: RecorderCommand, eventRecordingID: UUID? = nil) async -> RecordingFailure? {
        let reaction = core.send(command, state: state, eventRecordingID: eventRecordingID)
        let old = state
        state = reaction.state
        if old != state {
            logger.info("🔄 phase=\(String(describing: self.state.phase), privacy: .public)")
            for subscriber in subscribers.values { subscriber.yield(state) }
        }
        var failure: RecordingFailure?
        for effect in reaction.effects {
            let (followUp, effectFailure) = await perform(effect)
            if failure == nil { failure = effectFailure }
            if let followUp {
                let nestedFailure = await send(followUp, eventRecordingID: effect.recordingID)
                if failure == nil { failure = nestedFailure }
            }
        }
        if let failure { logger.error("❌ recording effect failed: \(String(describing: failure), privacy: .public)") }
        return failure
    }

    private func perform(_ effect: RecorderEffect) async -> (RecorderCommand?, RecordingFailure?) {
        switch effect {
        case .startLiveActivity(let id):
            switch await activity.start(recordingID: id, onEnd: { [weak self] in
                guard let self else { return }
                let request = await self.enqueue(.event(id, .liveActivityStartFailed(.liveActivityUnavailable("Required activity ended"))))
                _ = await request.result.value()
            }) {
            case .success: return (.liveActivityStarted, nil)
            case .failure(let failure): return (.liveActivityStartFailed(failure), failure)
            }
        case .startRecorder(let id, let cutoff):
            switch await recorder.start(recordingID: id, cutoff: cutoff, onEnd: { [weak self] failure in
                await self?.recorderEnded(recordingID: id, failure: failure)
            }, onAutoStop: { [weak self] cause in
                guard let self else { return }
                let request = await self.enqueue(.event(id, .autoStopReached(cause)))
                _ = await request.result.value()
            }) {
            case .success(let instant): return (.startSucceeded(startedAt: instant), nil)
            case .failure(let failure): return (.startFailed(failure), failure)
            }
        case .stopRecorder(let id, let disposition):
            switch await recorder.stop(recordingID: id, disposition: disposition) {
            case .stopped: return (.stopSucceeded, nil)
            case .stoppedWithFailure(let failure): return (.stopEndedWithFailure(failure), failure)
            case .stillRecording(let failure): return (.stopFailed(failure), failure)
            }
        case .endLiveActivity(let id, let ending):
            await activity.end(recordingID: id, ending: ending)
            return (nil, nil)
        case .armSafetyCutoff(let id, let after):
            guard state.phase.recordingID == id, case .recording = state.phase else { return (nil, nil) }
            cutoffTask?.cancel()
            let delay = delay
            cutoffTask = Task { [weak self] in
                guard !Task.isCancelled else { return }
                do { try await delay(after) } catch { return }
                guard !Task.isCancelled else { return }
                guard let self else { return }
                let request = await self.enqueue(.event(id, .safetyCutoffReached))
                _ = await request.result.value()
            }
            return (nil, nil)
        case .disarmSafetyCutoff:
            cutoffTask?.cancel()
            cutoffTask = nil
            return (nil, nil)
        }
    }
}

extension RecorderState.Phase {
    public var recordingID: UUID? {
        switch self {
        case .idle: nil
        case .starting(let id), .startingRecorder(let id), .recording(let id, _, _), .stopping(let id, _, _, _): id
        }
    }
}
