import Foundation

/// A recording's pause analysis (schema 1): counts and times only.
///
/// The log is the whole product of `PauseLogTracker`. No level, floor or
/// loudness value appears in the log or its encoding, so nothing about the
/// voice leaves the device through it.
public struct PauseLog: Codable, Equatable, Sendable {
    public let schema: Int
    public let recordingID: UUID
    public let sampleRateHz: Double
    public let samples: Int
    public let duration: Double
    public let margins: [Margin]

    public init(schema: Int, recordingID: UUID, sampleRateHz: Double, samples: Int, duration: Double, margins: [Margin]) {
        self.schema = schema
        self.recordingID = recordingID
        self.sampleRateHz = sampleRateHz
        self.samples = samples
        self.duration = duration
        self.margins = margins
    }

    /// One detection margin's view of the recording.
    public struct Margin: Codable, Equatable, Sendable {
        public let marginDB: Int
        /// Offset of the first voiced run of at least 0.15 s; nil when no
        /// speech was found.
        public let firstSpeech: Double?
        /// End of the last voiced run of at least 0.15 s; nil when no speech
        /// was found.
        public let lastSpeechEnd: Double?
        /// Closed pauses: silence spans that the next qualifying voiced run
        /// began.
        public let pauses: [Pause]
        /// Last speech end to recording end. A gap still open at the end is
        /// reported here, never as a pause; nil when no speech was found.
        public let trailingSilence: Double?

        public init(marginDB: Int, firstSpeech: Double?, lastSpeechEnd: Double?, pauses: [Pause], trailingSilence: Double?) {
            self.marginDB = marginDB
            self.firstSpeech = firstSpeech
            self.lastSpeechEnd = lastSpeechEnd
            self.pauses = pauses
            self.trailingSilence = trailingSilence
        }

        private enum CodingKeys: String, CodingKey {
            case marginDB, firstSpeech, lastSpeechEnd, pauses, trailingSilence
        }

        /// Every key is always encoded - the speech times as JSON null when
        /// absent - so one schema's key set never depends on what the
        /// recording contained. Decoding accepts both the nulls and their
        /// omission.
        public func encode(to encoder: Encoder) throws {
            var container = encoder.container(keyedBy: CodingKeys.self)
            try container.encode(marginDB, forKey: .marginDB)
            try container.encode(firstSpeech, forKey: .firstSpeech)
            try container.encode(lastSpeechEnd, forKey: .lastSpeechEnd)
            try container.encode(pauses, forKey: .pauses)
            try container.encode(trailingSilence, forKey: .trailingSilence)
        }
    }

    /// One pause: when it started and how long it lasted.
    public struct Pause: Codable, Equatable, Sendable {
        public let start: Double
        public let length: Double

        public init(start: Double, length: Double) {
            self.start = start
            self.length = length
        }
    }
}

/// Turns a stream of metered samples into a `PauseLog`.
///
/// The tracker is pure: it holds no clock, performs no I/O and knows nothing
/// about AVFoundation. The recorder feeds each metered sample as it arrives
/// (`offsetSeconds` from the recording start, `levelDBFS` as read) and calls
/// `finalize(recordingEnd:)` once the recording has ended; detection,
/// following the spec's rules, classifies every sample immediately:
///
/// - Levels clamp to [-120, 0] dBFS. The noise floor at each sample is the
///   10th percentile of every level so far, taken from a 1 dB histogram. The
///   first 0.5 s builds the floor only; its samples are never classified.
/// - Per margin in `marginsDB`, a sample is voiced when its level is at
///   least floor + margin. A voiced run of at least 0.15 s is speech; speech
///   begins at the first such run. After that, an unvoiced run of at least
///   0.3 s opens a pause that ends at the start of the next qualifying
///   voiced run, with shorter voiced blips staying inside it.
/// - A gap still open when the recording ends becomes trailing silence,
///   never a pause.
///
/// Times and counts only: no level, floor or loudness value is retained in
/// the output, and nothing is logged here.
public struct PauseLogTracker: Sendable {
    /// Detection margins, in dB above the noise floor. The log carries one
    /// margins entry per value, so one recording serves any threshold.
    public static let marginsDB: [Int] = [6, 10, 15]
    /// The opening of the recording builds the noise floor only.
    static let warmUpSeconds = 0.5
    /// A voiced run must last this long to be speech.
    static let minimumSpeechRun = 0.15
    /// An unvoiced run must last this long to open a pause.
    static let minimumPause = 0.3
    /// Every "at least" time comparison tolerates this much floating-point
    /// error, so a run built from offsets `n * 0.05` that is exactly the
    /// minimum by hand still qualifies.
    static let timeTolerance = 1e-9
    /// Output times are rounded to whole multiples of this many seconds.
    static let timeResolution = 0.05

    private let recordingID: UUID
    private let sampleRateHz: Double
    private var sampleCount = 0
    private var lastOffset: Double?
    /// 1 dB histogram of every clamped level so far; index 0 is -120 dB.
    /// One histogram serves every margin, whose floors are all the same.
    private var histogram = [Int](repeating: 0, count: 121)
    private var histogramTotal = 0
    private var margins: [MarginState] = Self.marginsDB.map { MarginState(marginDB: $0) }

    public init(recordingID: UUID, sampleRateHz: Double) {
        self.recordingID = recordingID
        self.sampleRateHz = sampleRateHz
    }

    /// Feeds one metered sample. `levelDBFS` is clamped to [-120, 0]; the
    /// sample extends the floor histogram, and the floor computed from it
    /// once is handed to every margin, which classifies the sample once the
    /// warm-up has passed.
    public mutating func add(offsetSeconds: Double, levelDBFS: Double) {
        let level = min(0, max(-120, levelDBFS))
        sampleCount += 1
        lastOffset = offsetSeconds
        histogram[Self.bin(of: level)] += 1
        histogramTotal += 1
        let floor = noiseFloor()
        for index in margins.indices {
            margins[index].add(level, floor: floor, at: offsetSeconds)
        }
    }

    /// Finishes the log. `recordingEnd` is the recording's end as the
    /// recorder reports it; the duration is the later of it and the last
    /// sample's offset plus one sampling interval, never negative, and it
    /// alone when no sample arrived. Each margin's open run is closed at
    /// that duration, so trailing silence runs to the recording's real end,
    /// an unclosed gap becomes trailing silence, and every time is rounded
    /// to 0.05 s. A pure function of the samples fed so far and
    /// `recordingEnd`; the caller owns writing the result out.
    public func finalize(recordingEnd: Double) -> PauseLog {
        let lastSampleEnd = lastOffset.map { $0 + 1 / sampleRateHz }
        let duration = max(0, max(recordingEnd, lastSampleEnd ?? 0))
        return PauseLog(
            schema: 1,
            recordingID: recordingID,
            sampleRateHz: sampleRateHz,
            samples: sampleCount,
            duration: Self.round(duration),
            margins: margins.map { $0.result(duration: duration) }
        )
    }

    /// The live state of one margin's detection while the recording runs:
    /// what the auto-stop rules read. Times and booleans only - no level,
    /// floor or loudness value.
    public struct LiveSilence: Equatable, Sendable {
        /// Speech has begun at this margin: a qualifying voiced run has been
        /// seen. A voiced run still open does not count yet, but it also
        /// closes `openStretchStart`, so a run in progress is never mistaken
        /// for silence.
        public let speechBegan: Bool
        /// Where the unvoiced stretch now open began: the run that opened it,
        /// with voiced blips shorter than the speech minimum staying inside
        /// it - exactly where the log would put that pause's `start`; nil
        /// while the current run is voiced, and before the first classified
        /// sample.
        public let openStretchStart: Double?

        public init(speechBegan: Bool, openStretchStart: Double?) {
            self.speechBegan = speechBegan
            self.openStretchStart = openStretchStart
        }
    }

    /// The read-only live state at `marginDB`: whether speech has begun and
    /// where the silence now open began. A pure function of the samples fed
    /// so far; the caller keeps feeding `add` whatever the rules decide.
    public func liveSilence(marginDB: Int) -> LiveSilence? {
        guard let index = Self.marginsDB.firstIndex(of: marginDB) else { return nil }
        return margins[index].liveSilence()
    }

    /// Rounds a time to a whole multiple of `timeResolution`.
    static func round(_ seconds: Double) -> Double {
        (seconds * 20).rounded() / 20
    }

    private static func bin(of level: Double) -> Int {
        min(120, max(0, Int(level.rounded(.down)) + 120))
    }

    /// The 10th percentile of every level so far, by nearest rank over the
    /// 1 dB histogram, as an integer dB value.
    private func noiseFloor() -> Double {
        let rank = (histogramTotal + 9) / 10
        var cumulative = 0
        for bin in histogram.indices {
            cumulative += histogram[bin]
            if cumulative >= rank { return Double(bin - 120) }
        }
        // Unreachable: the histogram holds at least the current sample.
        return -120
    }
}

/// One margin's streaming detection state: the run segmentation over the
/// floor the tracker hands in with each sample. Runs close only when the
/// classification flips or the recording ends, so a run's extent is always
/// first sample to the next differently classified sample.
private struct MarginState {
    let marginDB: Int
    var firstSpeech: Double?
    var lastSpeechEnd: Double?
    /// Start of the unvoiced run that opened the still-open pause.
    var openPauseStart: Double?
    var closedPauses: [(start: Double, end: Double)] = []
    var runIsVoiced: Bool?
    var runStart = 0.0

    mutating func add(_ level: Double, floor: Double, at offset: Double) {
        guard offset >= PauseLogTracker.warmUpSeconds - PauseLogTracker.timeTolerance else { return }
        let voiced = level >= floor + Double(marginDB)
        if let wasVoiced = runIsVoiced, voiced != wasVoiced {
            close(wasVoiced: wasVoiced, start: runStart, end: offset)
            runStart = offset
        } else if runIsVoiced == nil {
            runStart = offset
        }
        runIsVoiced = voiced
    }

    /// Closes one classified run `[start, end)`. A voiced run of at least
    /// `minimumSpeechRun` is speech: it closes the open pause and moves the
    /// last speech end (and sets first speech the first time - `firstSpeech`
    /// is the one record that speech has begun). An unvoiced run of at least
    /// `minimumPause` after speech began opens a pause. Everything else -
    /// blips, short gaps, silence before speech - changes nothing.
    private mutating func close(wasVoiced: Bool, start: Double, end: Double) {
        if wasVoiced {
            guard end - start >= PauseLogTracker.minimumSpeechRun - PauseLogTracker.timeTolerance else { return }
            if let pauseStart = openPauseStart {
                closedPauses.append((start: pauseStart, end: start))
                openPauseStart = nil
            }
            if firstSpeech == nil {
                firstSpeech = start
            }
            lastSpeechEnd = end
        } else if firstSpeech != nil,
                  end - start >= PauseLogTracker.minimumPause - PauseLogTracker.timeTolerance,
                  openPauseStart == nil {
            openPauseStart = start
        }
    }

    /// The live view the auto-stop rules read: speech has begun once a
    /// qualifying run has been seen, and the open unvoiced stretch runs from
    /// the pause it would open - or, before any run long enough to open one,
    /// the current run's start - with a voiced run leaving nothing open.
    func liveSilence() -> PauseLogTracker.LiveSilence {
        PauseLogTracker.LiveSilence(
            speechBegan: firstSpeech != nil,
            openStretchStart: runIsVoiced == false ? openPauseStart ?? runStart : nil
        )
    }

    /// Builds this margin's log entry, closing the open run at the
    /// recording's end. An unvoiced run still open never becomes a pause:
    /// the gap it sits in is reported through trailing silence instead.
    func result(duration: Double) -> PauseLog.Margin {
        var finished = self
        if let wasVoiced = finished.runIsVoiced {
            finished.close(wasVoiced: wasVoiced, start: finished.runStart, end: duration)
        }
        return PauseLog.Margin(
            marginDB: marginDB,
            firstSpeech: finished.firstSpeech.map(PauseLogTracker.round),
            lastSpeechEnd: finished.lastSpeechEnd.map(PauseLogTracker.round),
            pauses: finished.closedPauses.map {
                PauseLog.Pause(
                    start: PauseLogTracker.round($0.start),
                    length: PauseLogTracker.round($0.end - $0.start)
                )
            },
            trailingSilence: finished.lastSpeechEnd.map { PauseLogTracker.round(duration - $0) }
        )
    }
}
