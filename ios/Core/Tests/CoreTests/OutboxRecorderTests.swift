import Core
import Foundation
import Synchronization
import Testing

/// Native recorder double at the AVFoundation boundary. Starting "creates"
/// the capture file with invented non-audio bytes, as the real recorder
/// creates and holds its own file.
private actor NativeRecorder: RecorderEffecting {
    let outbox: CaptureOutbox
    var startResult: Result<ContinuousClock.Instant, RecordingFailure> = .success(.now)
    var stopResult: RecorderStopResult = .stopped
    var onEnd: (@Sendable (RecordingFailure?) async -> Void)?
    var onAutoStop: (@Sendable (AutoStopCause) async -> Void)?

    init(outbox: CaptureOutbox) { self.outbox = outbox }

    func start(recordingID: UUID, cutoff: Duration, onEnd: @escaping @Sendable (RecordingFailure?) async -> Void, onAutoStop: @escaping @Sendable (AutoStopCause) async -> Void) async -> Result<ContinuousClock.Instant, RecordingFailure> {
        try? Data("abc".utf8).write(to: outbox.audioURL(for: recordingID), options: .withoutOverwriting)
        self.onEnd = onEnd
        self.onAutoStop = onAutoStop
        return startResult
    }

    func stop(recordingID: UUID, disposition: CaptureDisposition) -> RecorderStopResult { stopResult }

    func failStart(_ failure: RecordingFailure) { startResult = .failure(failure) }
    func setStop(_ result: RecorderStopResult) { stopResult = result }
    func endItself(_ failure: RecordingFailure?) async { await onEnd?(failure) }
}

/// Deliverer double at the finalization boundary: records what it received.
private actor DeliverySpy: CaptureDeliverer {
    private(set) var finalized: [(capture: CaptureIdentity, readSource: HeldReadSource?)] = []

    func captureFinalized(_ capture: CaptureIdentity, readSource: HeldReadSource?) async {
        finalized.append((capture, readSource))
    }
}

/// Records every read source the recorder chain opened, so a source the
/// chain keeps to itself stays observable.
private final class OpenedSources: Sendable {
    private let opened = Mutex<[HeldReadSource]>([])

    func open(_ path: String) -> HeldReadSource? {
        guard let source = HeldReadSource(path: path) else { return nil }
        opened.withLock { $0.append(source) }
        return source
    }

    var last: HeldReadSource? { opened.withLock { $0.last } }
    var isEmpty: Bool { opened.withLock { $0.isEmpty } }
}

/// Activity double: every activity operation succeeds.
private actor RelayActivity: LiveActivityEffecting {
    func reconcile() async -> Result<Bool, RecordingFailure> { .success(false) }
    func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure> { .success(()) }
    func end(recordingID: UUID, ending: LiveActivityEnding) async {}
}

private let startedAt = Date(timeIntervalSince1970: 1_792_143_667.75)

@Suite struct OutboxRecorderTests {
    @Test func cleanNativeStopMakesTheCaptureSendable() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: DeliverySpy(), now: { startedAt })

        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        let result = await recorder.stop(recordingID: fixedCapture.id, disposition: .keep)

        guard case .stopped = result else { Issue.record("expected .stopped, got \(result)"); return }
        #expect(try files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test func cleanNativeStopHandsTheCaptureAndItsHeldReadSourceToTheDeliverer() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let sources = OpenedSources()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt }, openReadSource: sources.open)

        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        #expect(await deliverer.finalized.isEmpty)
        guard let held = sources.last else { Issue.record("no read source was opened during recording"); return }
        #expect(!held.isClosed)

        _ = await recorder.stop(recordingID: fixedCapture.id, disposition: .keep)

        #expect(await deliverer.finalized.map(\.capture) == [fixedCapture])
        let handed = await deliverer.finalized.first?.readSource
        #expect(held === sources.last)
        guard let source = handed else { Issue.record("the deliverer received no read source"); return }
        #expect(!source.isClosed)
        #expect(try source.readAll() == Data("abc".utf8))
        source.close()
    }

    @Test func aRecordingWithNoHeldReadSourceStillFinalizesAndReportsNil() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt }, openReadSource: { _ in nil })

        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        _ = await recorder.stop(recordingID: fixedCapture.id, disposition: .keep)

        #expect(await deliverer.finalized.map(\.capture) == [fixedCapture])
        #expect(await deliverer.finalized.first?.readSource == nil)
        #expect(try files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test func aStopThatCannotWriteTheReadyRecordHandsNothingOverAndClosesTheSource() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let sources = OpenedSources()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt }, openReadSource: sources.open)
        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        try FileManager.default.removeItem(at: files.outbox.audioURL(for: fixedCapture.id))

        let result = await recorder.stop(recordingID: fixedCapture.id, disposition: .keep)

        guard case .stoppedWithFailure = result else { Issue.record("expected .stoppedWithFailure, got \(result)"); return }
        #expect(await deliverer.finalized.isEmpty)
        #expect(sources.last?.isClosed == true)
    }

    enum Ending: String, CaseIterable {
        case failedPreparation, interrupted, finishedItselfCleanly, stopReportedFailure, stillRecording
    }

    @Test(arguments: Ending.allCases)
    func captureThatDidNotStopCleanlyIsKeptButNeverSendable(ending: Ending) async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let sources = OpenedSources()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt }, openReadSource: sources.open)
        if ending == .failedPreparation { await native.failStart(.storageUnavailable("prepare failed")) }

        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        switch ending {
        case .failedPreparation:
            break
        case .interrupted:
            await native.endItself(.recordingInterrupted("interrupted"))
            await native.setStop(.stoppedWithFailure(.recorderStopFailed("No owned recorder")))
        case .finishedItselfCleanly:
            await native.endItself(nil)
        case .stopReportedFailure:
            await native.setStop(.stoppedWithFailure(.recorderStopFailed("finalization not verified")))
        case .stillRecording:
            await native.setStop(.stillRecording(.recorderStopFailed("still active")))
        }
        _ = await recorder.stop(recordingID: fixedCapture.id, disposition: .keep)

        #expect(try files.outbox.entries() == [])
        #expect(FileManager.default.fileExists(atPath: files.outbox.audioURL(for: fixedCapture.id).path))
        #expect(await deliverer.finalized.isEmpty)
        switch ending {
        case .failedPreparation:
            #expect(sources.isEmpty)
        case .interrupted, .finishedItselfCleanly, .stopReportedFailure:
            #expect(sources.last?.isClosed == true)
        case .stillRecording:
            // The recorder is still running; its read source stays open with it.
            #expect(sources.last?.isClosed == false)
        }
    }

    /// A stop that carries the no-speech discard deletes the capture: no
    /// ready record, no handover to the delivery runtime, the file gone and
    /// the held read source closed.
    @Test func noSpeechStopDiscardsTheCaptureWithoutFinalizingIt() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let sources = OpenedSources()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt }, openReadSource: sources.open)

        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        let result = await recorder.stop(recordingID: fixedCapture.id, disposition: .discard)

        guard case .stopped = result else { Issue.record("expected .stopped, got \(result)"); return }
        #expect(await deliverer.finalized.isEmpty)
        #expect(try files.outbox.entries() == [])
        #expect(!FileManager.default.fileExists(atPath: files.outbox.audioURL(for: fixedCapture.id).path))
        #expect(sources.last?.isClosed == true)
    }

    /// A discard the outbox refuses - here because a ready record exists -
    /// keeps the capture retained and unsendable in the outbox's care and
    /// surfaces the failure, as a failed stop does.
    @Test func aDiscardTheOutboxRefusesKeepsTheCaptureAndSurfacesTheFailure() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let sources = OpenedSources()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt }, openReadSource: sources.open)
        _ = await recorder.start(recordingID: fixedCapture.id, cutoff: .seconds(30), onEnd: { _ in }, onAutoStop: { _ in })
        try files.markLegacyFinalized(fixedCapture)

        let result = await recorder.stop(recordingID: fixedCapture.id, disposition: .discard)

        guard case .stoppedWithFailure = result else { Issue.record("expected .stoppedWithFailure, got \(result)"); return }
        #expect(await deliverer.finalized.isEmpty)
        #expect(FileManager.default.fileExists(atPath: files.outbox.audioURL(for: fixedCapture.id).path))
        #expect(sources.last?.isClosed == true)
    }

    /// The delivery runtime hangs on the engine's stop outcome: only a stop
    /// the engine confirms as finalized reaches the deliverer, and nothing
    /// does while the recording runs.
    @Test func engineConfirmedFinalizedStopIsTheOnlyPathToTheDeliverer() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let native = NativeRecorder(outbox: files.outbox)
        let deliverer = DeliverySpy()
        let recorder = OutboxRecorder(recorder: native, outbox: files.outbox, deliverer: deliverer, now: { startedAt })
        let identifiers = Mutex([fixedCapture.id, UUID()])
        let engine = RecorderEngine(recorder: recorder, activity: RelayActivity(), identifier: { identifiers.withLock { $0.isEmpty ? UUID() : $0.removeFirst() } },
                                    // The safety cutoff never fires here; an immediate delay raced the
                                    // recorder that ends itself.
                                    delay: { _ in try await Task.sleep(for: .seconds(3600)) })

        _ = try await engine.requestStart().outcome()
        #expect(await deliverer.finalized.isEmpty)

        _ = try await engine.requestStop().outcome()
        #expect(await deliverer.finalized.map(\.capture) == [fixedCapture])

        // A recorder that ends itself never finalizes: no second handover.
        _ = try await engine.requestStart().outcome()
        await native.endItself(.recordingInterrupted("interrupted"))
        #expect(await deliverer.finalized.map(\.capture) == [fixedCapture])
    }
}
