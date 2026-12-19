import Core
import Foundation
import Testing

/// Behavior tests for the pause log, fed synthetic (offset, level) sample
/// sequences and read only through the public `PauseLogTracker` interface
/// (machine-made seam: synthetic feed in, finalized `PauseLog` out).
///
/// Every expected time is worked by hand from the spec's detection rules -
/// floor is the 10th percentile of a 1 dB histogram of clamped levels, the
/// first 0.5 s only builds the floor, a voiced run of at least 0.15 s is
/// speech, an unvoiced run of at least 0.3 s after speech opens a pause -
/// never by reimplementing the tracker. Sequences run at 20 Hz, matching the
/// recorder's 50 ms sampling, with silence at -60 dBFS, speech at -30 dBFS
/// (voiced at every margin) and a quiet run at -50 dBFS (voiced at the 6 and
/// 10 dB margins, unvoiced at 15 dB), so per-margin results differ.
@Suite struct PauseLogTests {
    private let recordingID = UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 8))

    private let silence = -60.0
    private let speech = -30.0
    private let quiet = -50.0

    private func finalizedLog(_ segments: [(count: Int, level: Double)], recordingEnd: Double = 0) -> PauseLog {
        var tracker = PauseLogTracker(recordingID: recordingID, sampleRateHz: 20)
        var index = 0
        for segment in segments {
            for _ in 0..<segment.count {
                tracker.add(offsetSeconds: Double(index) * 0.05, levelDBFS: segment.level)
                index += 1
            }
        }
        return tracker.finalize(recordingEnd: recordingEnd)
    }

    @Test func onePauseBetweenTwoSpeechRunsIsReportedPerMargin() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 first speech run
            (count: 20, level: silence),  // 1.00-1.95 gap
            (count: 10, level: quiet),    // 2.00-2.45 quiet speech
            (count: 10, level: silence),  // 2.50-2.95 tail
        ])

        #expect(log.schema == 1)
        #expect(log.recordingID == recordingID)
        #expect(log.sampleRateHz == 20)
        #expect(log.samples == 60)
        #expect(log.duration == 3.0)
        #expect(log.margins.map(\.marginDB) == [6, 10, 15])

        // At 6 and 10 dB the quiet run is speech, so the gap closes as one
        // pause from the first silent sample to the quiet run's start.
        for margin in log.margins[0...1] {
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 2.5)
            #expect(margin.pauses == [PauseLog.Pause(start: 1.0, length: 1.0)])
            #expect(margin.trailingSilence == 0.5)
        }
        // At 15 dB the quiet run is unvoiced, so the gap never closes: no
        // pause, and everything after the first run is trailing silence.
        let wide = log.margins[2]
        #expect(wide.firstSpeech == 0.5)
        #expect(wide.lastSpeechEnd == 1.0)
        #expect(wide.pauses.isEmpty)
        #expect(wide.trailingSilence == 2.0)
    }

    @Test func voicedBlipShorterThanTheSpeechMinimumDoesNotEndPause() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 7, level: silence),   // 1.00-1.30 silence, 0.35 s
            (count: 2, level: speech),    // 1.35-1.40 blip, 0.10 s
            (count: 7, level: silence),   // 1.45-1.75 silence, 0.35 s
            (count: 10, level: speech),   // 1.80-2.25 speech resumes
            (count: 10, level: silence),  // 2.30-2.75 tail
        ])

        for margin in log.margins {
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 2.3)
            #expect(margin.pauses == [PauseLog.Pause(start: 1.0, length: 0.8)])
            #expect(margin.trailingSilence == 0.5)
        }
    }

    @Test func gapShorterThanThePauseMinimumIsNotAPause() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 4, level: silence),   // 1.00-1.15 gap, 0.20 s
            (count: 10, level: speech),   // 1.20-1.65 speech continues
            (count: 2, level: silence),   // 1.70-1.75 tail
        ])

        for margin in log.margins {
            #expect(margin.pauses.isEmpty)
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 1.7)
            #expect(margin.trailingSilence == 0.1)
        }
    }

    @Test func noSpeechGivesNullSpeechTimesAndNoPauses() {
        let log = finalizedLog([(count: 60, level: silence)])

        #expect(log.samples == 60)
        #expect(log.duration == 3.0)
        for margin in log.margins {
            #expect(margin.firstSpeech == nil)
            #expect(margin.lastSpeechEnd == nil)
            #expect(margin.pauses.isEmpty)
            #expect(margin.trailingSilence == nil)
        }
    }

    @Test func recordingWithNoSpeechEncodesEveryMarginKeyWithNulls() throws {
        let log = finalizedLog([(count: 60, level: silence)])
        let data = try JSONEncoder().encode(log)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        let margins = try #require(object["margins"] as? [[String: Any]])
        #expect(margins.count == 3)
        for margin in margins {
            #expect(Set(margin.keys) == ["marginDB", "firstSpeech", "lastSpeechEnd", "trailingSilence", "pauses"])
            #expect(margin["firstSpeech"] is NSNull)
            #expect(margin["lastSpeechEnd"] is NSNull)
            #expect(margin["trailingSilence"] is NSNull)
            #expect((margin["pauses"] as? [Any])?.isEmpty == true)
        }
    }

    @Test func recordingEndLaterThanTheLastSampleSetsDurationAndLengthensTrailingSilence() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 30, level: silence),  // 1.00-2.45 silence to the end
        ], recordingEnd: 5.0)

        #expect(log.duration == 5.0)
        for margin in log.margins {
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 1.0)
            #expect(margin.pauses.isEmpty)
            #expect(margin.trailingSilence == 4.0)
        }
    }

    @Test func recordingEndEarlierThanTheLastSampleFallsBackToIt() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 2, level: silence),   // 1.00-1.05 tail; last sample ends 1.10
        ], recordingEnd: 0)

        #expect(log.duration == 1.1)
        for margin in log.margins {
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 1.0)
            #expect(margin.pauses.isEmpty)
            #expect(margin.trailingSilence == 0.1)
        }
    }

    /// Offsets are `Double(index) * 0.05`, so a run of exactly the minimum
    /// length lands a floating-point step below it: a voiced run at
    /// [0.85, 1.0) is 0.15 s by hand but 1.0 - 0.8500000000000001 in Double.
    /// The minimum must still accept it.
    @Test func voicedRunOfExactlyTheSpeechMinimumCountsAsSpeech() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 7, level: silence),   // 0.50-0.80 still unvoiced
            (count: 3, level: speech),    // 0.85-0.95 voiced [0.85, 1.0), exactly 0.15 s
            (count: 3, level: silence),   // 1.00-1.10 tail
        ])

        #expect(log.samples == 23)
        #expect(log.duration == 1.15)
        for margin in log.margins {
            #expect(margin.firstSpeech == 0.85)
            #expect(margin.lastSpeechEnd == 1.0)
            #expect(margin.pauses.isEmpty)
            #expect(margin.trailingSilence == 0.15)
        }
    }

    /// Same construction for the pause minimum: [1.7, 2.0) is 0.3 s by hand
    /// but 0.2999999999999998 in Double, and must still open a pause that
    /// the next qualifying voiced run closes.
    @Test func unvoicedRunOfExactlyThePauseMinimumOpensAPause() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 24, level: speech),   // 0.50-1.65 speech
            (count: 6, level: silence),   // 1.70-1.95 unvoiced [1.7, 2.0), exactly 0.3 s
            (count: 5, level: speech),    // 2.00-2.20 speech resumes, closing the pause
            (count: 4, level: silence),   // 2.25-2.40 tail
        ])

        #expect(log.samples == 49)
        #expect(log.duration == 2.45)
        for margin in log.margins {
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 2.25)
            #expect(margin.pauses == [PauseLog.Pause(start: 1.7, length: 0.3)])
            #expect(margin.trailingSilence == 0.2)
        }
    }

    /// The floor's nearest rank can land exactly on a bin boundary: from
    /// the 13th sample on, only two samples sit in the -80 dBFS bin, the
    /// rank is 2, and the cumulative count reaches it exactly there - a
    /// tie. The tied bin decides the floor: taking it (-80) makes the
    /// following -50 dBFS samples voiced at every margin, so speech begins;
    /// skipping it (a `>` comparison instead of `>=`) would put the floor
    /// at -40 or higher and leave the whole recording unvoiced.
    @Test func noiseFloorTieAtTheRankUsesTheTiedBin() {
        let log = finalizedLog([
            (count: 10, level: -40.0),  // 0.00-0.45 builds the floor only
            (count: 2, level: -80.0),   // 0.50-0.55 rank reached at the -80 bin
            (count: 10, level: -50.0),  // 0.60-1.05 voiced only under the tied floor
        ])

        #expect(log.samples == 22)
        #expect(log.duration == 1.1)
        for margin in log.margins {
            #expect(margin.firstSpeech == 0.6)
            #expect(margin.lastSpeechEnd == 1.0)
            #expect(margin.pauses.isEmpty)
            #expect(margin.trailingSilence == 0.1)
        }
    }

    @Test func openPauseAtTheEndIsTrailingSilenceNotAPause() {
        let log = finalizedLog([
            (count: 10, level: silence),  // 0.00-0.45 builds the floor only
            (count: 10, level: speech),   // 0.50-0.95 speech
            (count: 30, level: silence),  // 1.00-2.45 silence to the end
        ])

        for margin in log.margins {
            #expect(margin.firstSpeech == 0.5)
            #expect(margin.lastSpeechEnd == 1.0)
            #expect(margin.pauses.isEmpty)
            #expect(margin.trailingSilence == 1.5)
        }
    }

    @Test func encodedJSONHasExactlyTheSchemaKeysAndNoLevelLikeKey() throws {
        let log = finalizedLog([
            (count: 10, level: silence),
            (count: 10, level: speech),
            (count: 20, level: silence),
            (count: 10, level: quiet),
            (count: 10, level: silence),
        ])
        let data = try JSONEncoder().encode(log)
        let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])

        #expect(Set(object.keys) == ["schema", "recordingID", "sampleRateHz", "samples", "duration", "margins"])
        #expect(object["schema"] as? Int == 1)
        #expect(object["samples"] as? Int == 60)
        #expect(object["duration"] as? Double == 3.0)

        let margins = try #require(object["margins"] as? [[String: Any]])
        #expect(margins.count == 3)
        for margin in margins {
            #expect(Set(margin.keys) == ["marginDB", "firstSpeech", "lastSpeechEnd", "pauses", "trailingSilence"])
            let pauses = try #require(margin["pauses"] as? [[String: Any]])
            for pause in pauses {
                #expect(Set(pause.keys) == ["start", "length"])
            }
        }

        assertNoLevelLikeKeys(in: object)
    }

    /// Schema 1's keys are times and counts only; no key anywhere in the
    /// encoded tree may name a level, floor or loudness value.
    private func assertNoLevelLikeKeys(in value: Any, path: String = "root") {
        let levelLike = ["level", "floor", "power", "loudness", "amplitude", "volume"]
        if let object = value as? [String: Any] {
            for (key, child) in object {
                #expect(!levelLike.contains { key.lowercased().contains($0) }, "\(path).\(key) is level-like")
                assertNoLevelLikeKeys(in: child, path: "\(path).\(key)")
            }
        } else if let array = value as? [Any] {
            for (index, child) in array.enumerated() {
                assertNoLevelLikeKeys(in: child, path: "\(path)[\(index)]")
            }
        }
    }
}
