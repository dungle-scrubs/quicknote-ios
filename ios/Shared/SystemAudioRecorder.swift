import AudioToolbox
import AVFAudio
import Core
import Foundation
import os

@MainActor
final class SystemAudioRecorder: NSObject, RecorderEffecting, AVAudioRecorderDelegate {
    private struct Session {
        let id: UUID
        let recorder: AVAudioRecorder
        let onEnd: @Sendable (RecordingFailure?) async -> Void
        let onAutoStop: @Sendable (AutoStopCause) async -> Void
    }

    private var owned: Session?
    private var pauseTracker: PauseLogTracker?
    private var autoStopRules = AutoStopRules()
    private var pauseSampling: Task<Void, Never>?
    private var interruptionObserver: (any NSObjectProtocol)?
    private let logger = Logger(subsystem: "org.quicknote.capture", category: "audio")

    func start(recordingID: UUID, cutoff: Duration, onEnd: @escaping @Sendable (RecordingFailure?) async -> Void, onAutoStop: @escaping @Sendable (AutoStopCause) async -> Void) async -> Result<ContinuousClock.Instant, RecordingFailure> {
        let began = ContinuousClock.now
        logger.info("⬆️ prepare audio - id=\(recordingID, privacy: .public)")
        defer { logger.info("⬇️ prepare audio completed - elapsed=\(ContinuousClock.now - began)") }
        #if targetEnvironment(simulator)
        // Fail closed: a simulator build must never capture the host microphone.
        return .failure(.simulatorRecordingDisabled)
        #else
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return .failure(.recorderStartFailed("Recording must execute in the app process, not its extension"))
        }
        guard owned == nil else { return .failure(.recorderStartFailed("A recorder is already owned")) }
        switch AVAudioApplication.shared.recordPermission {
        case .granted: break
        case .denied: return .failure(.microphoneDenied)
        case .undetermined:
            return .failure(.recorderStartFailed("Set up microphone permission in the unlocked app first"))
        @unknown default:
            return .failure(.recorderStartFailed("Unknown microphone permission state"))
        }

        let audioSession = AVAudioSession.sharedInstance()
        var diagnosticOperation: QuicknoteDiagnostics.AudioOperation = .setCategory
        do {
            QuicknoteDiagnostics.audio(.setCategory, stage: .entered)
            try audioSession.setCategory(.playAndRecord, mode: .default, options: [.mixWithOthers])
            QuicknoteDiagnostics.audio(.setCategory, stage: .succeeded)
            diagnosticOperation = .setActive
            QuicknoteDiagnostics.audio(.setActive, stage: .entered)
            try audioSession.setActive(true)
            QuicknoteDiagnostics.audio(.setActive, stage: .succeeded)
        } catch {
            QuicknoteDiagnostics.audio(diagnosticOperation, stage: .failed, error: error)
            let detail = error.localizedDescription + " " + RecordingFailureContext.describe(step: diagnosticOperation.rawValue, error: error)
            _ = deactivateSession()
            return .failure(.audioSessionSetupFailed(detail))
        }

        // The Lock Screen control's hold-to-stop buzzes through this
        // allowance: iOS otherwise mutes system sounds and haptics while a
        // session records from the microphone. A failure to set it is logged
        // and never blocks recording.
        QuicknoteDiagnostics.audio(.allowHaptics, stage: .entered)
        do {
            try audioSession.setAllowHapticsAndSystemSoundsDuringRecording(true)
            QuicknoteDiagnostics.audio(.allowHaptics, stage: .succeeded)
        } catch {
            QuicknoteDiagnostics.audio(.allowHaptics, stage: .failed, error: error)
            logger.error("❌ haptics during recording not allowed: \(String(describing: error), privacy: .private)")
        }

        var preparingRecorder: AVAudioRecorder?
        do {
            diagnosticOperation = .prepareRecordingFile
            QuicknoteDiagnostics.audio(.prepareRecordingFile, stage: .entered)
            let (url, protection) = try prepareRecordingFile(recordingID)
            QuicknoteDiagnostics.audio(.prepareRecordingFile, stage: .succeeded)
            diagnosticOperation = .recorderConstructor
            QuicknoteDiagnostics.audio(.recorderConstructor, stage: .entered)
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC,
                AVSampleRateKey: 44_100.0,
                AVNumberOfChannelsKey: 1,
                AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue,
            ])
            preparingRecorder = recorder
            QuicknoteDiagnostics.audio(.recorderConstructor, stage: .succeeded)
            diagnosticOperation = .prepareToRecord
            QuicknoteDiagnostics.audio(.prepareToRecord, stage: .entered)
            guard recorder.prepareToRecord() else {
                QuicknoteDiagnostics.audio(.prepareToRecord, stage: .returnedFalse, flag: false)
                throw RecordingFailure.recorderStartFailed("prepareToRecord returned false")
            }
            QuicknoteDiagnostics.audio(.prepareToRecord, stage: .succeeded, flag: true)
            diagnosticOperation = .readProtection
            let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
            guard attributes[.protectionKey] as? FileProtectionType == protection else {
                throw RecordingFailure.storageUnavailable("Recorder-created file did not inherit the outbox directory's protection class")
            }
            diagnosticOperation = .protectRecordingFile
            QuicknoteDiagnostics.audio(.protectRecordingFile, stage: .entered)
            // Keep inherited protection; do not reassign it on the open file.
            try excludeFromBackup(url, protection: protection)
            QuicknoteDiagnostics.audio(.protectRecordingFile, stage: .succeeded)
            // Metering must be enabled before record(); the pause log samples
            // the meter while the owned session records.
            recorder.isMeteringEnabled = true
            recorder.delegate = self
            owned = Session(id: recordingID, recorder: recorder, onEnd: onEnd, onAutoStop: onAutoStop)
            pauseTracker = PauseLogTracker(recordingID: recordingID, sampleRateHz: 20)
            autoStopRules = AutoStopRules()
            installInterruptionObserver(recordingID)
            diagnosticOperation = .record
            QuicknoteDiagnostics.audio(.record, stage: .entered)
            guard recorder.record() else {
                QuicknoteDiagnostics.audio(.record, stage: .returnedFalse, flag: false)
                throw RecordingFailure.recorderStartFailed("record() returned false")
            }
            QuicknoteDiagnostics.audio(.record, stage: .succeeded, flag: true)
            startPauseSampling(recordingID: recordingID)
            logger.notice("✅ audio started - id=\(recordingID, privacy: .public)")
            // One short vibration the moment the microphone is live, so the
            // owner knows the note is recording without looking: the Audio
            // Services vibration is asynchronous fire-and-forget, so it never
            // delays the recording, and the haptics allowance set above lets
            // it through while the microphone runs. The function returns no
            // failure, so only the request is logged.
            logger.notice("📳 buzz requested - id=\(recordingID, privacy: .public)")
            AudioServicesPlaySystemSound(kSystemSoundID_Vibrate)
            return .success(.now)
        } catch {
            QuicknoteDiagnostics.audio(diagnosticOperation, stage: .failed, error: error)
            let context = RecordingFailureContext.describe(step: diagnosticOperation.rawValue, error: error)
            QuicknoteDiagnostics.audio(.cleanupPreparation, stage: .entered)
            preparingRecorder?.delegate = nil
            preparingRecorder?.stop()
            owned = nil
            pauseTracker = nil
            removeInterruptionObserver()
            // Retain failed preparations as well as completed test recordings.
            QuicknoteDiagnostics.audio(.cleanupPreparation, stage: .observation)
            let cleanupFailure = deactivateSession()
            let failure: RecordingFailure
            switch error as? RecordingFailure {
            case .storageUnavailable(let detail): failure = .storageUnavailable(detail + " " + context)
            case .recorderStartFailed(let detail): failure = .recorderStartFailed(detail + " " + context)
            default: failure = .recorderStartFailed(error.localizedDescription + " " + context)
            }
            logger.error("❌ audio start failed: \(String(describing: failure), privacy: .private)")
            if let cleanupFailure { logger.error("❌ audio cleanup: \(String(describing: cleanupFailure), privacy: .private)") }
            return .failure(failure)
        }
        #endif
    }

    func stop(recordingID: UUID, disposition: CaptureDisposition) async -> RecorderStopResult {
        // The native stop is the same whatever happens to the capture; the
        // disposition is the outbox wrapper's to apply once this returns.
        logger.info("⬆️ stop audio - id=\(recordingID, privacy: .public)")
        defer { logger.info("⬇️ stop audio completed - id=\(recordingID, privacy: .public)") }
        guard let session = owned else {
            return .stoppedWithFailure(.recorderStopFailed("No owned recorder; output finalization was not verified"))
        }
        guard session.id == recordingID else {
            return .stillRecording(.recorderStopFailed("The request does not own the current recorder"))
        }
        let recordingEnd = session.recorder.currentTime
        session.recorder.stop()
        guard !session.recorder.isRecording else {
            return .stillRecording(.recorderStopFailed("The recorder remains active"))
        }
        session.recorder.delegate = nil
        owned = nil
        removeInterruptionObserver()
        finalizePauseLog(recordingEnd: recordingEnd)
        if let failure = deactivateSession() { return .stoppedWithFailure(failure) }
        return .stopped
    }

    nonisolated func audioRecorderDidFinishRecording(_ recorder: AVAudioRecorder, successfully flag: Bool) {
        let identity = ObjectIdentifier(recorder)
        let failure: RecordingFailure? = flag ? nil : .recordingInterrupted("Recorder finished unsuccessfully")
        Task { @MainActor [weak self] in await self?.finished(identity, failure: failure) }
    }

    nonisolated func audioRecorderEncodeErrorDidOccur(_ recorder: AVAudioRecorder, error: (any Error)?) {
        QuicknoteDiagnostics.audio(.encodingError, stage: .failed, error: error)
        let identity = ObjectIdentifier(recorder)
        Task { @MainActor [weak self] in
            let detail = (error?.localizedDescription ?? "Unknown encoding error") + " " + RecordingFailureContext.describe(step: "encoding", error: error)
            await self?.finished(identity, failure: .recordingInterrupted(detail))
        }
    }

    private func finished(_ identity: ObjectIdentifier, failure: RecordingFailure?) async {
        guard let session = owned, ObjectIdentifier(session.recorder) == identity else { return }
        let recordingEnd = session.recorder.currentTime
        session.recorder.delegate = nil
        session.recorder.stop()
        owned = nil
        removeInterruptionObserver()
        finalizePauseLog(recordingEnd: recordingEnd)
        let cleanupFailure = deactivateSession()
        await session.onEnd(failure ?? cleanupFailure)
    }

    /// Samples the recorder's meter every 50 ms on the main actor while the
    /// session it belongs to is owned, feeding the pause tracker with the
    /// recorder's currentTime as the offset and asking the auto-stop rules
    /// after each sample; on a cause, one notice carries times only and the
    /// callback ends the note through the engine. Stops when cancelled or
    /// when the session is no longer current.
    private func startPauseSampling(recordingID: UUID) {
        pauseSampling?.cancel()
        pauseSampling = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let self, let session = self.owned, session.id == recordingID else { return }
                session.recorder.updateMeters()
                let offsetSeconds = session.recorder.currentTime
                self.pauseTracker?.add(
                    offsetSeconds: offsetSeconds,
                    levelDBFS: Double(session.recorder.averagePower(forChannel: 0))
                )
                if let tracker = self.pauseTracker,
                   let cause = self.autoStopRules.evaluate(tracker: tracker, offsetSeconds: offsetSeconds) {
                    logger.notice("🤫 auto-stop - id=\(recordingID, privacy: .public) cause=\(cause, privacy: .public) at=\(offsetSeconds, privacy: .public)")
                    await session.onAutoStop(cause)
                }
                try? await Task.sleep(for: .milliseconds(50))
            }
        }
    }

    /// Stops meter sampling and writes the pause log exactly once per
    /// recording: the first of stop or finished to run consumes the tracker,
    /// so a later run does nothing. `recordingEnd` is the recorder's
    /// currentTime read before the recorder stopped, and becomes the log's
    /// duration when it outlasts the last sample. One notice per recording
    /// carries the public fields; an encode or write failure is logged and
    /// never changes the recorder's result.
    private func finalizePauseLog(recordingEnd: Double) {
        pauseSampling?.cancel()
        pauseSampling = nil
        guard let tracker = pauseTracker else { return }
        pauseTracker = nil
        let log = tracker.finalize(recordingEnd: recordingEnd)
        let margin10 = log.margins.first { $0.marginDB == 10 }
        let pauses10 = margin10.map { String($0.pauses.count) } ?? "none"
        let trailing10 = margin10.flatMap(\.trailingSilence).map { String($0) } ?? "none"
        logger.notice(
            "📋 pause log - id=\(log.recordingID, privacy: .public) samples=\(log.samples, privacy: .public) duration=\(log.duration, privacy: .public) pauses10=\(pauses10, privacy: .public) trailing10=\(trailing10, privacy: .public)"
        )
        do {
            // Its own folder in Application Support, a sibling of the capture
            // outbox and never inside it.
            let directory = URL.applicationSupportDirectory
                .appendingPathComponent("QuicknotePauses", isDirectory: true)
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication]
            )
            try enforceProtection(.completeUntilFirstUserAuthentication, on: directory)
            try excludeFromBackup(directory, protection: .completeUntilFirstUserAuthentication)
            let url = directory.appendingPathComponent(log.recordingID.uuidString + ".json", isDirectory: false)
            let data = try JSONEncoder().encode(log)
            try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
            try enforceProtection(.completeUntilFirstUserAuthentication, on: url)
            try excludeFromBackup(url, protection: .completeUntilFirstUserAuthentication)
        } catch {
            logger.error("❌ pause log not written: \(String(describing: error), privacy: .private)")
        }
    }

    /// Reassigns the protection class only when the item does not already
    /// carry it.
    private func enforceProtection(_ protection: FileProtectionType, on url: URL) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.protectionKey] as? FileProtectionType != protection else { return }
        try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
    }

    private func installInterruptionObserver(_ id: UUID) {
        removeInterruptionObserver()
        interruptionObserver = NotificationCenter.default.addObserver(forName: AVAudioSession.interruptionNotification, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] notification in
            let type = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            guard type == AVAudioSession.InterruptionType.began.rawValue else { return }
            Task { @MainActor in
                guard let self, let session = self.owned, session.id == id else { return }
                await self.finished(ObjectIdentifier(session.recorder), failure: .recordingInterrupted("Audio session interrupted; no automatic restart"))
            }
        }
    }

    private func removeInterruptionObserver() {
        if let interruptionObserver { NotificationCenter.default.removeObserver(interruptionObserver) }
        interruptionObserver = nil
    }

    /// New recordings and the outbox records written beside them inherit the
    /// outbox directory's class: complete until first user authentication, so
    /// the held read descriptor opens while the phone is locked and each new
    /// note sends at once.
    private static let outboxProtection: FileProtectionType = .completeUntilFirstUserAuthentication
    /// A recording may inherit the new class or the stricter one the directory
    /// keeps until a launch with protected data available moves it.
    private static let recordingProtections: [FileProtectionType] = [outboxProtection, .completeUnlessOpen]
    private static let storageLogger = Logger(subsystem: "org.quicknote.capture", category: "audio")

    private func prepareRecordingFile(_ id: UUID) throws -> (url: URL, protection: FileProtectionType) {
        let outbox = CaptureStorage.outbox
        let directory = outbox.directory
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        // Directory metadata only: no outbox record is read on Start, and the
        // class move never fails a recording: a public line says so when it
        // could not be made.
        guard let protection = try Self.relaxOutboxProtection(), Self.recordingProtections.contains(protection) else {
            throw RecordingFailure.storageUnavailable("Outbox protection could not be verified")
        }
        if try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup != true {
            try excludeFromBackup(directory, protection: protection)
        }
        let attributes = try FileManager.default.attributesOfItem(atPath: directory.path)
        guard attributes[.protectionKey] as? FileProtectionType == protection,
              try directory.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw RecordingFailure.storageUnavailable("Outbox protection or backup exclusion could not be verified")
        }
        let url = outbox.audioURL(for: id)
        guard !FileManager.default.fileExists(atPath: url.path) else {
            throw RecordingFailure.storageUnavailable("Recording output already exists; it will not be overwritten")
        }
        // prepareToRecord must create and hold open the file itself. A precreated,
        // closed protected file cannot be reopened while locked.
        return (url, protection)
    }

    /// Moves the outbox directory to the class new recordings inherit, and
    /// returns the class the directory carries on return. Files created in a
    /// directory inherit its class; existing files keep their own class, and
    /// nothing here reassigns a closed file. A move that cannot be made, for
    /// example while locked on the first launch after the install, leaves the
    /// stricter class in place: recording proceeds with the inherited class, a
    /// public line says so, and the next launch with protected data available
    /// makes the move.
    static func relaxOutboxProtection() throws -> FileProtectionType? {
        let directory = CaptureStorage.outbox.directory
        let current = try Self.protection(of: directory)
        guard current != Self.outboxProtection else { return current }
        do {
            try FileManager.default.setAttributes([.protectionKey: Self.outboxProtection], ofItemAtPath: directory.path)
        } catch {
            Self.storageLogger.error("❌ outbox protection class not changed - recording proceeds with the inherited class")
            return current
        }
        return try Self.protection(of: directory)
    }

    private static func protection(of url: URL) throws -> FileProtectionType? {
        try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType
    }

    private func excludeFromBackup(_ source: URL, protection: FileProtectionType) throws {
        var url = source
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try url.setResourceValues(values)
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard attributes[.protectionKey] as? FileProtectionType == protection,
              try url.resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true else {
            throw RecordingFailure.storageUnavailable("File protection or backup exclusion could not be verified")
        }
    }

    private func deactivateSession() -> RecordingFailure? {
        QuicknoteDiagnostics.audio(.deactivateSession, stage: .entered)
        do {
            try AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
            QuicknoteDiagnostics.audio(.deactivateSession, stage: .succeeded)
            return nil
        } catch {
            QuicknoteDiagnostics.audio(.deactivateSession, stage: .failed, error: error)
            return .audioSessionSetupFailed("Deactivation failed: " + error.localizedDescription + " " + RecordingFailureContext.describe(step: "deactivateSession", error: error))
        }
    }
}
