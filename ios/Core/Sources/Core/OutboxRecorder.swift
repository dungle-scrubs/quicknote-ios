import Foundation
import os

/// Makes a capture sendable at its native finalization boundary, and hands
/// each finalized capture to the delivery runtime with the read descriptor
/// held on the open recording since recording start.
///
/// Wraps the recorder chain the engine drives. A ready record is created only
/// when `stop` for the owned capture returns `.stopped`: the native recorder
/// returned from stop with the file closed. A failed start, a recorder that
/// ended itself (interruption, encoding error or an unrequested finish), a stop
/// that reports a failure, and a stop that leaves the recorder running all
/// leave the file retained but unsendable, and no delivery is started. A stop
/// that carries the discard - the no-speech rule - deletes the file instead,
/// with no ready record, so nothing is ever sent or handed off for it.
public actor OutboxRecorder: RecorderEffecting {
    private let recorder: any RecorderEffecting
    private let outbox: CaptureOutbox
    private let deliverer: any CaptureDeliverer
    private let now: @Sendable () -> Date
    private let openReadSource: @Sendable (String) -> HeldReadSource?
    private let logger = Logger(subsystem: "org.quicknote.capture", category: "lifecycle")
    private var owned: CaptureIdentity?
    private var heldReadSource: HeldReadSource?

    public init(
        recorder: any RecorderEffecting,
        outbox: CaptureOutbox,
        deliverer: any CaptureDeliverer,
        now: @escaping @Sendable () -> Date = { Date() },
        openReadSource: @escaping @Sendable (String) -> HeldReadSource? = { HeldReadSource(path: $0) }
    ) {
        self.recorder = recorder
        self.outbox = outbox
        self.deliverer = deliverer
        self.now = now
        self.openReadSource = openReadSource
    }

    public func start(recordingID: UUID, cutoff: Duration, onEnd: @escaping @Sendable (RecordingFailure?) async -> Void, onAutoStop: @escaping @Sendable (AutoStopCause) async -> Void) async -> Result<ContinuousClock.Instant, RecordingFailure> {
        // The protocol carries whole seconds; flooring here keeps the
        // identity stable across the ready record and every retry.
        let capturedAt = Date(timeIntervalSince1970: now().timeIntervalSince1970.rounded(.down))
        owned = CaptureIdentity(id: recordingID, capturedAt: capturedAt)
        let result = await recorder.start(recordingID: recordingID, cutoff: cutoff, onEnd: { [weak self] failure in
            await self?.release(recordingID)
            await onEnd(failure)
        }, onAutoStop: onAutoStop)
        if case .failure = result {
            release(recordingID)
            return result
        }
        // Hold one read descriptor on the open recording for the immediate
        // automatic send. Nil when it cannot be opened, for example while the
        // device is locked at recording start: the capture still records and
        // stays pending for a later by-path send after unlock.
        guard owned?.id == recordingID else { return result }
        heldReadSource = openReadSource(outbox.audioURL(for: recordingID).path)
        return result
    }

    public func stop(recordingID: UUID, disposition: CaptureDisposition) async -> RecorderStopResult {
        let result = await recorder.stop(recordingID: recordingID, disposition: disposition)
        guard let capture = owned, capture.id == recordingID else { return result }
        switch result {
        case .stopped:
            owned = nil
            switch disposition {
            case .keep:
                do {
                    try outbox.markFinalized(capture)
                } catch {
                    closeHeldReadSource()
                    return .stoppedWithFailure(.storageUnavailable("The capture was kept but could not be marked ready to send"))
                }
                // The ready record is written, so the capture became sendable
                // now: hand it to the delivery runtime with the descriptor held
                // since recording. The runtime closes the descriptor when its
                // send settles.
                let source = heldReadSource
                heldReadSource = nil
                await deliverer.captureFinalized(capture, readSource: source)
                return .stopped
            case .discard:
                // The capture holds no words worth keeping: close the held
                // descriptor, then ask the outbox to delete the file. No ready
                // record is written, so the delivery runtime never hears of it.
                closeHeldReadSource()
                do {
                    try outbox.discard(capture)
                    logger.notice("🗑️ capture discarded - id=\(capture.id.uuidString, privacy: .public)")
                } catch {
                    // A failed delete keeps the file retained and unsendable,
                    // like a failed stop, so the note ends with a surfaced
                    // failure instead of nothing heard.
                    logger.error("❌ capture not discarded - id=\(capture.id.uuidString, privacy: .public) \(Self.discardFailureFields(error), privacy: .public)")
                    return .stoppedWithFailure(.storageUnavailable("The capture was kept but could not be discarded"))
                }
                return .stopped
            }
        case .stoppedWithFailure:
            owned = nil
            closeHeldReadSource()
            return result
        case .stillRecording:
            return result
        }
    }

    private func release(_ recordingID: UUID) {
        if owned?.id == recordingID { owned = nil }
        closeHeldReadSource()
    }

    private func closeHeldReadSource() {
        heldReadSource?.close()
        heldReadSource = nil
    }

    /// The failure fields a discard logs: the outbox's own refusal by name,
    /// every other failure as storage with its errno. Ids, categories and
    /// the errno number only.
    static func discardFailureFields(_ error: Error) -> String {
        switch error as? CaptureOutbox.OutboxError {
        case .alreadyRecorded?: return "category=alreadyRecorded"
        case .unavailable(let errno)?: return "category=storage errno=\(errno)"
        default: return "category=storage"
        }
    }
}
