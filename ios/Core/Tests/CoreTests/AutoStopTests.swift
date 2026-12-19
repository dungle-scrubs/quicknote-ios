import Core
import Foundation
import Testing

/// Behavior tests for the auto-stop rules, fed the same synthetic (offset,
/// level) sample sequences as the pause log tests and read only through the
/// public `PauseLogTracker` + `AutoStopRules` interfaces (machine-made seam:
/// samples in, cause out). The rules read the tracker's live state, so the
/// rules never re-implement floor or run detection; every expected time is
/// worked by hand from the detection rules - the first 0.5 s only builds
/// the floor, a voiced run of at least 0.15 s is speech, an unvoiced run of
/// at least 0.3 s opens a pause. Sequences run at 20 Hz, matching the
/// recorder's 50 ms sampling, with silence at -60 dBFS and speech at
/// -30 dBFS (voiced at the 15 dB margin the rules read).
@Suite struct AutoStopTests {
    private let recordingID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 9))

    private let silence = -60.0
    private let speech = -30.0

    /// One rule firing: its cause and the offset it fired at.
    private struct Firing: Equatable {
        let cause: AutoStopCause
        let at: Double
    }

    /// Feeds the sequence one sample at a time, asking the rules after each
    /// `add`, and collects every firing - so a first firing at the wrong
    /// offset, or a second firing, both fail.
    private func firings(_ segments: [(count: Int, level: Double)]) -> [Firing] {
        var tracker = PauseLogTracker(recordingID: recordingID, sampleRateHz: 20)
        var rules = AutoStopRules()
        var fired: [Firing] = []
        var index = 0
        for segment in segments {
            for _ in 0..<segment.count {
                let offset = Double(index) * 0.05
                tracker.add(offsetSeconds: offset, levelDBFS: segment.level)
                if let cause = rules.evaluate(tracker: tracker, offsetSeconds: offset) {
                    fired.append(Firing(cause: cause, at: offset))
                }
                index += 1
            }
        }
        return fired
    }

    /// Speech ends at 1.0 s (the first sample after it is unvoiced), so the
    /// note ends at 4.0 s - one sample short, at 3.95 s, does not qualify.
    @Test func stopsThreeSecondsAfterSpeechEndsAndNotAt3_95() {
        let fired = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 62, level: silence),  // 1.00-4.05 silence after speech
        ])

        #expect(fired == [Firing(cause: .pauseAfterSpeech, at: 4.0)])
    }

    /// A 0.10 s voiced blip (shorter than the 0.15 s speech minimum) at
    /// 3.0 s stays inside the stretch that opened at 1.0 s, as in the log,
    /// so the note still ends at 4.0 s, not 6.1 s.
    @Test func blipShorterThanTheSpeechMinimumStaysInsideTheStretch() {
        let fired = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 40, level: silence),  // 1.00-2.95 silence, opens the stretch
            (count: 2, level: speech),    // 3.00-3.05 blip, 0.10 s
            (count: 80, level: silence),  // 3.10-7.05 silence continues
        ])

        #expect(fired == [Firing(cause: .pauseAfterSpeech, at: 4.0)])
    }

    /// A 0.20 s speech run at 3.0 s qualifies, so the stretch restarts from
    /// its end at 3.2 s and the note ends at 6.2 s, not 4.0 s. The offset
    /// `Double(124) * 0.05` is exactly the 6.2 literal on this sample grid,
    /// unlike the 9.2 case the pause log tests note for their minima.
    @Test func qualifyingSpeechRunResetsTheStretch() {
        let fired = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 40, level: silence),  // 1.00-2.95 silence
            (count: 4, level: speech),    // 3.00-3.15 speech resumes, 0.20 s
            (count: 122, level: silence), // 3.20-9.25 silence after speech
        ])

        #expect(fired == [Firing(cause: .pauseAfterSpeech, at: 6.2)])
    }

    /// A tail at floor + 10 dB is voiced at the 6 dB margin but not at
    /// 15 dB: the 20 leading silence samples hold the 10th-percentile
    /// floor at -60 while the 122 tail samples play. The tail outlasts the
    /// pause, yet at the rules' 15 dB margin it is unvoiced, so the
    /// stretch opens when the loud speech ends at 1.5 s and the note ends
    /// at 4.5 s - the tail does not hold it open. At 6 dB the tail counts
    /// as speech, the stretch would open only at 7.6 s, and nothing fires
    /// inside the sequence, so this test fails if the margin drops to 6.
    @Test func tailVoicedAtSixButNotFifteenDecibelsDoesNotHoldTheNoteOpen() {
        let fired = firings([
            (count: 20, level: silence),  // 0.00-0.95 builds the floor and anchors it at -60
            (count: 10, level: speech),   // 1.00-1.45 speech
            (count: 122, level: -50.0),   // 1.50-7.55 tail at floor + 10 dB, longer than the pause
            (count: 2, level: silence),   // 7.60-7.65 silence after the tail
        ])

        #expect(fired == [Firing(cause: .pauseAfterSpeech, at: 4.5)])
    }

    /// Speech ends at 1.0 s: a 3 s unvoiced stretch ends the note at 4.0 s,
    /// and a 2.9 s one, through 3.90 s, does not.
    @Test func threeSecondStretchAfterSpeechFiresAndA2_9OneDoesNot() {
        let fires = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 61, level: silence),  // 1.00-4.00 a 3 s stretch
        ])
        #expect(fires == [Firing(cause: .pauseAfterSpeech, at: 4.0)])

        let doesNot = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 59, level: silence),  // 1.00-3.90 a 2.9 s stretch
        ])
        #expect(doesNot.isEmpty)
    }

    /// With no speech at all, nothing fires until 6.0 s from the recording
    /// start, then the note ends with the no-speech cause.
    @Test func noSpeechFiresAtSixSecondsAndNotBefore() {
        let fired = firings([
            (count: 122, level: silence), // 0.00-6.05 silence throughout
        ])

        #expect(fired == [Firing(cause: .noSpeech, at: 6.0)])
    }

    /// Speech beginning at 5.95 s is still in progress at the 6.0 s limit,
    /// so the no-speech rule holds while the current run is voiced and the
    /// note is never cut off under the speech that is beginning.
    @Test func speechBeginningJustBeforeTheLimitPreventsNoSpeech() {
        let fired = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 109, level: silence), // 0.50-5.90 no speech yet
            (count: 8, level: speech),    // 5.95-6.30 speech beginning
        ])

        #expect(fired.isEmpty)
    }

    /// A 0.10 s voiced onset at 5.90 s - shorter than the 0.15 s speech
    /// minimum, so it never counts as speech - resets the open unvoiced
    /// stretch to 6.0 s. The no-speech rule therefore does not fire at 6.0 s
    /// while the word continues; it fires only once a further full second of
    /// quiet has held, at 7.0 s, so a word beginning just before the limit
    /// either qualifies as speech or is followed by a full second of quiet.
    @Test func voicedOnsetJustBeforeTheLimitDelaysNoSpeechUntilASecondOfQuietHolds() {
        let fired = firings([
            (count: 118, level: silence), // 0.00-5.85 builds the floor, no speech
            (count: 2, level: speech),    // 5.90-5.95 a 0.10 s voiced onset
            (count: 21, level: silence),  // 6.00-7.00 quiet after the onset
        ])

        #expect(fired == [Firing(cause: .noSpeech, at: 7.0)])
    }

    /// Each rule's cause is returned at most once per recording: samples
    /// keep arriving after the firing, well past both limits, and the rules
    /// stay silent while the recorder stops.
    @Test func aCauseFiresAtMostOncePerRecording() {
        let afterSpeech = firings([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 140, level: silence), // 1.00-7.95 silence past the firing
        ])
        #expect(afterSpeech == [Firing(cause: .pauseAfterSpeech, at: 4.0)])

        let withoutSpeech = firings([
            (count: 230, level: silence), // 0.00-11.45 silence past the firing
        ])
        #expect(withoutSpeech == [Firing(cause: .noSpeech, at: 6.0)])
    }
}
