import Foundation

/// Recording-state domain logic for the Quicknote native probe.
///
/// This module owns recording lifecycle decisions only. It performs no I/O,
/// touches no audio hardware, and knows nothing about AVFoundation,
/// AppIntents, ActivityKit, or SwiftUI. Adapters feed commands in (user
/// requests, effect results, timer events) and perform the effects out.
///
/// The reducer is a total function of (command, state) -> reaction, so every
/// command is answered in every phase: either a transition with explicit
/// effects, or a recorded ignored-command result. Nothing is silently
/// dropped, and no phase combination can represent contradictory state.
public struct RecorderCore: Sendable {

    /// The 2-minute safety cutoff for this disposable test app.
    /// This bounds probe recordings only; it is not a v1 recording-duration
    /// specification.
    public let safetyCutoff: Duration

    public init(safetyCutoff: Duration = .seconds(120)) {
        self.safetyCutoff = safetyCutoff
    }

    /// Handles one command and returns the resulting reaction.
    ///
    /// Pure and deterministic: identical (command, state) input always
    /// produces an identical reaction, with no clock, random, or global
    /// access. Recording identities are supplied by the request boundary.
    public func send(_ command: RecorderCommand, state: RecorderState, eventRecordingID: UUID?) -> RecorderReaction {
        if command.isSessionEvent {
            guard let eventRecordingID, eventRecordingID == state.phase.recordingID else {
                return .ignoring(command, in: state)
            }
        }
        switch command {

        case .start(let id):
            switch state.phase {
            case .idle:
                return RecorderReaction(
                    state: RecorderState(phase: .starting(id: id), lastError: state.lastError),
                    effects: [.startLiveActivity(recordingID: id)]
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .startSucceeded(let startedAt):
            switch state.phase {
            case .startingRecorder(let id):
                return RecorderReaction(
                    state: RecorderState(
                        phase: .recording(id: id, startedAt: startedAt, activity: .active),
                        lastError: nil
                    ),
                    effects: [.armSafetyCutoff(recordingID: id, after: safetyCutoff)]
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .startFailed(let failure):
            switch state.phase {
            case .startingRecorder(let id):
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: [.endLiveActivity(recordingID: id, ending: .immediate)]
                )
            case .starting:
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: []
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .liveActivityStarted:
            switch state.phase {
            case .starting(let id):
                return RecorderReaction(
                    state: RecorderState(phase: .startingRecorder(id: id), lastError: state.lastError),
                    effects: [.startRecorder(recordingID: id, cutoff: safetyCutoff)]
                )
            case .recording(let id, let startedAt, .pending):
                return RecorderReaction(
                    state: RecorderState(
                        phase: .recording(id: id, startedAt: startedAt, activity: .active),
                        lastError: state.lastError
                    ),
                    effects: []
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .liveActivityStartFailed(let failure):
            switch state.phase {
            case .starting:
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: []
                )
            case .recording(let id, let startedAt, let activity):
                let reason = StopReason.liveActivityFailed
                return RecorderReaction(
                    state: RecorderState(
                        phase: .stopping(
                            id: id,
                            startedAt: startedAt,
                            activity: activity,
                            reason: reason
                        ),
                        lastError: failure
                    ),
                    effects: [.stopRecorder(recordingID: id, disposition: reason.captureDisposition)]
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .stop:
            switch state.phase {
            case .recording(let id, let startedAt, let activity):
                let reason = StopReason.userRequest
                return RecorderReaction(
                    state: RecorderState(
                        phase: .stopping(
                            id: id,
                            startedAt: startedAt,
                            activity: activity,
                            reason: reason
                        ),
                        lastError: state.lastError
                    ),
                    effects: [.stopRecorder(recordingID: id, disposition: reason.captureDisposition)]
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .stopSucceeded, .stopEndedWithFailure:
            switch state.phase {
            case .stopping(let id, _, let activity, let reason):
                let failure: RecordingFailure?
                let ending: LiveActivityEnding
                if case .stopEndedWithFailure(let detail) = command {
                    failure = detail
                    // A stop that ended with a failure never says done
                    // talking, whatever the reason: the note did not end
                    // cleanly by itself, so the banner goes away at once.
                    ending = .immediate
                } else {
                    failure = state.lastError
                    ending = reason.liveActivityEnding
                }
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: cleanupEffects(recordingID: id, activity: activity, ending: ending)
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .stopFailed(let failure):
            switch state.phase {
            case .stopping(let id, let startedAt, let activity, _):
                // The recorder is still running and the required Live
                // Activity stays up; the failure is surfaced, not hidden,
                // and the recorder-side record(forDuration:) backstop still
                // bounds the recording.
                return RecorderReaction(
                    state: RecorderState(
                        phase: .recording(id: id, startedAt: startedAt, activity: activity),
                        lastError: failure
                    ),
                    effects: []
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .safetyCutoffReached:
            switch state.phase {
            case .recording(let id, let startedAt, let activity):
                let reason = StopReason.safetyCutoff
                return RecorderReaction(
                    state: RecorderState(
                        phase: .stopping(
                            id: id,
                            startedAt: startedAt,
                            activity: activity,
                            reason: reason
                        ),
                        lastError: state.lastError
                    ),
                    effects: [.stopRecorder(recordingID: id, disposition: reason.captureDisposition)]
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .autoStopReached(let cause):
            switch state.phase {
            case .recording(let id, let startedAt, let activity):
                let reason = StopReason.autoStop(cause)
                return RecorderReaction(
                    state: RecorderState(
                        phase: .stopping(
                            id: id,
                            startedAt: startedAt,
                            activity: activity,
                            reason: reason
                        ),
                        lastError: state.lastError
                    ),
                    effects: [.stopRecorder(recordingID: id, disposition: reason.captureDisposition)]
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .recorderStoppedItself:
            switch state.phase {
            case .recording(let id, _, let activity):
                // The recorder ended on its own (the record(forDuration:)
                // backstop elapsed). No stopRecorder effect: issuing one
                // would duplicate the stop.
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: state.lastError),
                    effects: cleanupEffects(recordingID: id, activity: activity, ending: .immediate)
                )
            default:
                return RecorderReaction.ignoring(command, in: state)
            }

        case .recoveredInterruption(let failure):
            guard case .idle = state.phase else {
                return .ignoring(command, in: state)
            }
            return RecorderReaction(state: RecorderState(phase: .idle, lastError: failure), effects: [])

        case .recordingFailed(let failure):
            switch state.phase {
            case .recording(let id, _, let activity):
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: cleanupEffects(recordingID: id, activity: activity, ending: .immediate)
                )
            case .stopping(let id, _, let activity, _):
                // The recorder died while a stop was in flight; the pending
                // stop result becomes moot, so resolve to idle now.
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: cleanupEffects(recordingID: id, activity: activity, ending: .immediate)
                )
            case .startingRecorder(let id):
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: [.endLiveActivity(recordingID: id, ending: .immediate)]
                )
            case .starting:
                return RecorderReaction(
                    state: RecorderState(phase: .idle, lastError: failure),
                    effects: []
                )
            case .idle:
                return RecorderReaction.ignoring(command, in: state)
            }
        }
    }

    /// Terminal cleanup for a recording that has ended: the safety cutoff is
    /// disarmed unconditionally (it was armed when recording began), and the
    /// Live Activity is ended only if it actually started.
    private func cleanupEffects(recordingID: UUID, activity: ActivityStatus, ending: LiveActivityEnding) -> [RecorderEffect] {
        var effects: [RecorderEffect] = []
        if activity == .active {
            effects.append(.endLiveActivity(recordingID: recordingID, ending: ending))
        }
        effects.append(.disarmSafetyCutoff(recordingID: recordingID))
        return effects
    }
}

/// Observable recording state. The phase is a tagged variant, so mutually
/// exclusive lifecycle states cannot contradict each other, and the recording
/// id, start time, and activity status travel with the phase that owns them.
public struct RecorderState: Equatable, Sendable {
    public var phase: Phase
    /// The most recent failure surfaced to the UI. Cleared by the next
    /// successful start. Present alongside .idle means the last attempt
    /// failed; it never means a recording is in trouble right now.
    public var lastError: RecordingFailure?

    public init(phase: Phase, lastError: RecordingFailure? = nil) {
        self.phase = phase
        self.lastError = lastError
    }

    /// The state before any command.
    public static let idle = RecorderState(phase: .idle)

    public enum Phase: Equatable, Sendable {
        case idle
        case starting(id: UUID)
        case startingRecorder(id: UUID)
        case recording(id: UUID, startedAt: ContinuousClock.Instant, activity: ActivityStatus)
        case stopping(id: UUID, startedAt: ContinuousClock.Instant, activity: ActivityStatus, reason: StopReason)
    }
}

/// Status of the Live Activity that AudioRecordingIntent requires throughout
/// a recording.
public enum ActivityStatus: Equatable, Sendable {
    /// Recording has started; the Live Activity has not been confirmed yet.
    case pending
    /// The Live Activity is active.
    case active
}

/// Why a recording is being stopped.
public enum StopReason: Equatable, Sendable {
    case userRequest
    case safetyCutoff
    case liveActivityFailed
    case autoStop(AutoStopCause)
}

/// What a stop does with the capture it ends, decided by the reducer from
/// the stop reason and carried by the stop effect: the recorder stops the
/// same either way, and the outbox applies the decision.
public enum CaptureDisposition: Equatable, Sendable {
    /// The capture keeps today's path: a clean stop makes it sendable.
    case keep
    /// The capture is deleted once the recorder has stopped: it holds no
    /// words worth keeping, so it is never sent, listed or handed off.
    case discard
}

extension StopReason {
    /// Only a note the no-speech rule ended holds no words worth keeping:
    /// the recorder stops as usual and the capture is deleted, while every
    /// other stop keeps today's send path.
    var captureDisposition: CaptureDisposition {
        switch self {
        case .autoStop(.noSpeech): .discard
        case .userRequest, .safetyCutoff, .liveActivityFailed, .autoStop(.pauseAfterSpeech): .keep
        }
    }

    /// Only a note that ended by itself after a pause in speech ends as
    /// done talking, and only a no-speech note ends as nothing heard; every
    /// other end goes away at once, unless a delivery owns the banner, where
    /// this ending only picks its opening state.
    var liveActivityEnding: LiveActivityEnding {
        switch self {
        case .autoStop(.pauseAfterSpeech): .doneTalking
        case .autoStop(.noSpeech): .nothingHeard
        case .userRequest, .safetyCutoff, .liveActivityFailed: .immediate
        }
    }
}

/// Honest failures surfaced to the UI. Each carries at most a diagnostic
/// string (error descriptions, paths) - never audio content.
public enum RecordingFailure: Error, Equatable, Sendable {
    case microphoneDenied
    case simulatorRecordingDisabled
    case audioSessionSetupFailed(String)
    case recorderStartFailed(String)
    case recorderStopFailed(String)
    case storageUnavailable(String)
    case liveActivityUnavailable(String)
    case recordingInterrupted(String)
}

/// Inputs to the reducer.
public enum RecorderCommand: Equatable, Sendable {
    // User-facing requests (app UI or the Lock Screen control's intent).
    case start(recordingID: UUID)
    case stop
    // Recorder effect results.
    case startSucceeded(startedAt: ContinuousClock.Instant)
    case startFailed(RecordingFailure)
    case stopSucceeded
    case stopEndedWithFailure(RecordingFailure)
    case stopFailed(RecordingFailure)
    // Live Activity effect results.
    case liveActivityStarted
    case liveActivityStartFailed(RecordingFailure)
    // Safety cutoff timer.
    case safetyCutoffReached
    // Auto-stop rules: the recorder's pause detection fired for this note.
    case autoStopReached(AutoStopCause)
    // Recorder-side termination: the record(forDuration:) backstop elapsed,
    // or the recorder reported an end the app did not initiate.
    case recorderStoppedItself
    case recordingFailed(RecordingFailure)
    case recoveredInterruption(RecordingFailure)
}

/// Side effects the engine adapter must perform. The reducer emits each
/// effect exactly once at the transition that requires it.
public enum RecorderEffect: Equatable, Sendable {
    case startRecorder(recordingID: UUID, cutoff: Duration)
    case stopRecorder(recordingID: UUID, disposition: CaptureDisposition)
    case startLiveActivity(recordingID: UUID)
    case endLiveActivity(recordingID: UUID, ending: LiveActivityEnding)
    case armSafetyCutoff(recordingID: UUID, after: Duration)
    case disarmSafetyCutoff(recordingID: UUID)
}

/// The full answer to one command: the next state, the effects to perform,
/// and, when the command was not applicable, a record of what was ignored.
/// An ignored command is reported, never silently dropped.
public struct RecorderReaction: Equatable, Sendable {
    public let state: RecorderState
    public let effects: [RecorderEffect]
    public let ignored: IgnoredCommand?

    public init(state: RecorderState, effects: [RecorderEffect], ignored: IgnoredCommand? = nil) {
        self.state = state
        self.effects = effects
        self.ignored = ignored
    }

    public static func ignoring(_ command: RecorderCommand, in state: RecorderState) -> RecorderReaction {
        RecorderReaction(state: state, effects: [], ignored: IgnoredCommand(command: command, phase: state.phase))
    }
}

/// A command that was not applicable in the current phase, recorded for
/// diagnostics so duplicate or out-of-phase requests are observable.
public struct IgnoredCommand: Equatable, Sendable {
    public let command: RecorderCommand
    public let phase: RecorderState.Phase
}

// MARK: - Diagnostic descriptions (state and error names only; no payloads)

extension RecorderState.Phase: CustomStringConvertible {
    public var description: String {
        switch self {
        case .idle: return "idle"
        case .starting(let id): return "starting(\(id.uuidString))"
        case .startingRecorder(let id): return "startingRecorder(\(id.uuidString))"
        case .recording(let id, let startedAt, let activity):
            return "recording(\(id.uuidString), started: \(startedAt), activity: \(activity))"
        case .stopping(let id, _, let activity, let reason):
            return "stopping(\(id.uuidString), activity: \(activity), reason: \(reason))"
        }
    }
}

extension ActivityStatus: CustomStringConvertible {
    public var description: String {
        switch self {
        case .pending: return "pending"
        case .active: return "active"
        }
    }
}

extension StopReason: CustomStringConvertible {
    public var description: String {
        switch self {
        case .userRequest: return "userRequest"
        case .safetyCutoff: return "safetyCutoff"
        case .liveActivityFailed: return "liveActivityFailed"
        case .autoStop(let cause): return "autoStop(\(cause))"
        }
    }
}

extension RecordingFailure: CustomStringConvertible {
    public var description: String {
        switch self {
        case .microphoneDenied: return "microphoneDenied"
        case .simulatorRecordingDisabled: return "simulatorRecordingDisabled"
        case .audioSessionSetupFailed(let detail): return "audioSessionSetupFailed(\(detail))"
        case .recorderStartFailed(let detail): return "recorderStartFailed(\(detail))"
        case .recorderStopFailed(let detail): return "recorderStopFailed(\(detail))"
        case .storageUnavailable(let detail): return "storageUnavailable(\(detail))"
        case .liveActivityUnavailable(let detail): return "liveActivityUnavailable(\(detail))"
        case .recordingInterrupted(let detail): return "recordingInterrupted(\(detail))"
        }
    }
}
