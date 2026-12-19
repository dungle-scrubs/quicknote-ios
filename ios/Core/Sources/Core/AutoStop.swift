import Foundation

/// Why a note ended by itself (spec Solution item 4): the cause the
/// auto-stop rules report to the recorder.
public enum AutoStopCause: Equatable, Sendable {
    /// Speech had begun at the 15 dB margin, then the unvoiced stretch
    /// outlasted the pause limit.
    case pauseAfterSpeech
    /// Speech never began at the 15 dB margin before the no-speech limit.
    case noSpeech
}

/// Ends a note by itself once the owner falls silent (spec Solution item 4,
/// user story 11): the pause log's own live detection at the 15 dB margin,
/// with no second detector.
///
/// The rules are pure: after each sample the caller hands in the tracker
/// whose live state the rules read, and `evaluate` returns the cause once
/// the recording qualifies - at most once per recording, so samples keep
/// feeding the tracker until the recorder stops without the rules firing
/// again.
public struct AutoStopRules: Sendable {
    /// The detection margin, one of `PauseLogTracker.marginsDB`.
    public static let marginDB = 15
    /// An unvoiced stretch this long after speech ends the note.
    public static let pauseAfterSpeechSeconds = 3.0
    /// This long after the recording start without any speech ends the note.
    public static let noSpeechSeconds = 6.0
    /// The open unvoiced stretch must also have lasted this long at the
    /// no-speech limit. A voiced blip resets the stretch, so a word
    /// beginning just before the limit either qualifies as speech or is
    /// followed by this much quiet before the note is discarded.
    public static let noSpeechQuietSeconds = 1.0

    private var fired = false

    public init() {}

    /// Evaluates both rules at `offsetSeconds`, the offset of the sample
    /// just fed to `tracker`. Pause after speech fires once the open
    /// unvoiced stretch has lasted `pauseAfterSpeechSeconds`, measured from
    /// where it began - the time the pause log would record as that pause's
    /// `start`, so voiced blips shorter than the speech minimum stay inside
    /// the stretch and qualifying speech resets it. No speech fires only
    /// once the offset has reached `noSpeechSeconds` and the open unvoiced
    /// stretch has lasted `noSpeechQuietSeconds` - a voiced blip resets the
    /// stretch - so speech beginning at the limit is never cut off, and a
    /// word beginning just before it is deleted only after a full second
    /// of quiet. Returns nil until a rule qualifies, and nil again once one
    /// has fired.
    public mutating func evaluate(tracker: PauseLogTracker, offsetSeconds: Double) -> AutoStopCause? {
        guard !fired,
              let silence = tracker.liveSilence(marginDB: Self.marginDB),
              let openStretchStart = silence.openStretchStart else { return nil }
        let cause: AutoStopCause
        if silence.speechBegan {
            guard offsetSeconds - openStretchStart >= Self.pauseAfterSpeechSeconds - PauseLogTracker.timeTolerance else {
                return nil
            }
            cause = .pauseAfterSpeech
        } else {
            guard offsetSeconds >= Self.noSpeechSeconds - PauseLogTracker.timeTolerance,
                  offsetSeconds - openStretchStart >= Self.noSpeechQuietSeconds - PauseLogTracker.timeTolerance else { return nil }
            cause = .noSpeech
        }
        fired = true
        return cause
    }
}

extension AutoStopCause: CustomStringConvertible {
    public var description: String {
        switch self {
        case .pauseAfterSpeech: return "pauseAfterSpeech"
        case .noSpeech: return "noSpeech"
        }
    }
}
