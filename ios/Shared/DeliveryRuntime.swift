import Core
import Foundation
import OSLog

/// The automatic first attempt runs beside the engine, outside the screen
/// UI. Failed attempts hand their held bytes to the background session;
/// manual Send keeps its own guards through the same sender.
@MainActor
final class DeliveryRuntime: CaptureDeliverer {
    static let shared = DeliveryRuntime()

    let sender: CaptureSender
    private let backgroundSession: BackgroundURLSession
    private let queue: QueuedDelivery
    private let activity = DeliveryLiveActivity.shared
    private var settlingBanners = 0
    nonisolated static let logger = Logger(subsystem: "org.quicknote.capture", category: "delivery")
    private var attempt: Attempt?
    private var started = false
    private var sessionCompletion: (() -> Void)?
    private var queueRecovery: Task<Bool, Never>?
    private var settleContinuations: [UUID: AsyncStream<Void>.Continuation] = [:]

    private struct Attempt {
        let token: UUID
        let capture: CaptureIdentity
        let began: ContinuousClock.Instant
        let source: HeldReadSource
        let task: Task<Void, Never>
    }

    private init() {
        let raw = Bundle.main.object(forInfoDictionaryKey: "QuicknoteReceiverURL") as? String
        let endpoint = ReceiverEndpoint.parse(raw)
        sender = CaptureSender(outbox: CaptureStorage.outbox, endpoint: endpoint, transport: URLSessionTransport())
        backgroundSession = BackgroundURLSession()
        queue = QueuedDelivery(outbox: CaptureStorage.outbox, endpoint: endpoint, session: backgroundSession, event: Self.log)
        backgroundSession.completed = { [weak self] record, reply in
            guard let self else { return }
            do { try self.queue.receive(record: record, reply: reply) }
            catch { Self.log(.failed(record.capture.id, category: .storage)) }
        }
        backgroundSession.finishedEvents = { [weak self] in self?.finishSessionEvents() }
    }

    private var sendInFlight: Bool { attempt != nil }
    private var bannerSettling: Bool { settlingBanners > 0 }
    private var recoveringQueue: Bool { queueRecovery != nil }
    var busy: Bool { sendInFlight || bannerSettling || recoveringQueue || sessionCompletion != nil }

    /// Reconnect on every launch, even when the owner never opens a screen.
    func start() {
        guard !started else { return }
        started = true
        backgroundSession.connect()
        recoverQueue()
    }

    func refreshQueue() async -> Bool {
        let recovery = recoverQueue()
        return await withTaskCancellationHandler {
            let success = await recovery.value
            return success && !Task.isCancelled
        } onCancel: {
            recovery.cancel()
        }
    }

    @discardableResult
    private func recoverQueue() -> Task<Bool, Never> {
        if let queueRecovery { return queueRecovery }
        let task = Task {
            defer {
                queueRecovery = nil
                notifySettled()
            }
            var success = true
            do { try await queue.rearm() }
            catch is CancellationError { return false }
            catch {
                Self.log(.failed(nil, category: .queueRecovery))
                success = false
            }
            guard !Task.isCancelled else { return false }
            if RecordingFailureContext.protectedDataAvailable?() == true {
                do { try await queue.migratePending(skipping: { self.attempt?.capture.id }) }
                catch is CancellationError { return false }
                catch {
                    Self.log(.failed(nil, category: .storage))
                    success = false
                }
            }
            return success
        }
        queueRecovery = task
        return task
    }

    func handleSessionEvents(completion: @escaping () -> Void) {
        sessionCompletion = completion
        start()
        notifySettled()
    }

    private func finishSessionEvents() {
        guard let completion = sessionCompletion else { return }
        // Delegate callbacks and this handler run on the main queue. Keep
        // the exit hold until after the system's completion handler returns.
        completion()
        sessionCompletion = nil
        notifySettled()
    }

    func settleStream() -> AsyncStream<Void> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(1))
        settleContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { @MainActor in self?.removeContinuation(id) }
        }
        return stream
    }

    func captureFinalized(_ capture: CaptureIdentity, readSource: HeldReadSource?) async {
        guard let readSource else {
            Self.logger.error("❌ auto-send not started - id=\(capture.id.uuidString, privacy: .public) category=noHeldReadSource")
            return
        }
        if sender.isConfigured { await activity.beginDelivery(recordingID: capture.id) }
        guard attempt == nil else {
            Self.logger.error("❌ auto-send not started - id=\(capture.id.uuidString, privacy: .public) category=sendInFlight")
            finishBanner(capture, source: readSource, after: .failed(.sendInFlight))
            readSource.close()
            return
        }
        let token = UUID()
        let began = ContinuousClock.now
        let task = Task {
            Self.logger.notice("📤 auto-send start - id=\(capture.id.uuidString, privacy: .public)")
            let outcome = await sender.send(capture, request: .automatic(readSource))
            // Expiry may already have handed this note off and released its
            // descriptor. A late first-attempt result must not settle a new one.
            guard attempt?.token == token else { return }
            let elapsed = String(describing: ContinuousClock.now - began)
            let result: FirstAttemptOutcome
            switch outcome {
            case .success:
                Self.logger.notice("✅ auto-send completed - id=\(capture.id.uuidString, privacy: .public) elapsed=\(elapsed, privacy: .public)")
                result = .completed
            case .failure(let failure):
                Self.logger.error("❌ auto-send failed - id=\(capture.id.uuidString, privacy: .public) category=\(failure.logCategory, privacy: .public) elapsed=\(elapsed, privacy: .public)")
                result = .failed(failure)
            }
            finishBanner(capture, source: readSource, after: result)
            readSource.close()
            attempt = nil
            notifySettled()
        }
        attempt = Attempt(token: token, capture: capture, began: began, source: readSource, task: task)
    }

    /// The expiry handler must publish the waiting copy before relinquishing
    /// background time, not wait for the in-process transport to cancel. The
    /// process may end right after, so the system's session handler is
    /// called now and the launch recovery stops; the next launch re-arms and
    /// migrates again, and its press ends a banner left on Sending.
    func backgroundTimeExpired() {
        if let attempt {
            let elapsed = String(describing: ContinuousClock.now - attempt.began)
            Self.logger.notice("⏳ auto-send failed - id=\(attempt.capture.id.uuidString, privacy: .public) category=backgroundTimeExpired elapsed=\(elapsed, privacy: .public)")
            finishBanner(attempt.capture, source: attempt.source, after: .backgroundTimeExpired)
            attempt.task.cancel()
            attempt.source.close()
            self.attempt = nil
            notifySettled()
        }
        finishSessionEvents()
        queueRecovery?.cancel()
    }

    private func handoff(_ capture: CaptureIdentity, source: HeldReadSource, after outcome: FirstAttemptOutcome) -> Bool {
        do { return try queue.handoff(capture, source: source, after: outcome) }
        catch {
            Self.log(.failed(capture.id, category: .waitingCopy))
            return false
        }
    }

    private func finishBanner(_ capture: CaptureIdentity, source: HeldReadSource, after outcome: FirstAttemptOutcome) {
        let handedOff = handoff(capture, source: source, after: outcome)
        guard let ending = LiveActivityEnding.deliveryOutcome(outcome, handedOff: handedOff,
                                                             receiverConfigured: sender.isConfigured) else { return }
        // Keep the exit hold until the activity has its final content and
        // dismissal policy, including a hand-off made by the expiry handler.
        settlingBanners += 1
        Task {
            await activity.finishDelivery(recordingID: capture.id, ending: ending)
            settlingBanners -= 1
            notifySettled()
        }
    }

    private func notifySettled() {
        for continuation in settleContinuations.values { continuation.yield() }
    }

    private func removeContinuation(_ id: UUID) {
        settleContinuations[id] = nil
    }

    private static func log(_ event: HandoffEvent) {
        switch event {
        case .queued(let id):
            Self.logger.notice("📤 handoff queued - id=\(id.uuidString, privacy: .public)")
        case .retryScheduled(let id, let date):
            Self.logger.notice("⏳ handoff retry scheduled - id=\(id.uuidString, privacy: .public) earliest=\(date.timeIntervalSince1970, privacy: .public)")
        case .completed(let id):
            Self.logger.notice("✅ handoff completed - id=\(id.uuidString, privacy: .public)")
        case .waitingCopyDeleted(let id):
            Self.logger.notice("✅ waiting copy deleted - id=\(id.uuidString, privacy: .public)")
        case .kept(let id, let code):
            Self.logger.error("❌ handoff kept - id=\(id.uuidString, privacy: .public) category=\(code.rawValue, privacy: .public)")
        case .failed(let id, let category):
            Self.logger.error("❌ handoff failed - id=\(id?.uuidString ?? "none", privacy: .public) category=\(category.rawValue, privacy: .public)")
        case .migrationScanned(let unqueued, let alreadyQueued, let delivered):
            Self.logger.notice("📤 migration scanned - unqueued=\(unqueued, privacy: .public) alreadyQueued=\(alreadyQueued, privacy: .public) delivered=\(delivered, privacy: .public)")
        case .migrationQueued(let ids):
            let joined = ids.map(\.uuidString).joined(separator: ",")
            Self.logger.notice("📤 migration queued - count=\(ids.count, privacy: .public) ids=\(joined, privacy: .public)")
        }
    }
}

extension SendFailure {
    var logCategory: String {
        switch self {
        case .notConfigured: "notConfigured"
        case .appNotActive: "appNotActive"
        case .protectedDataUnavailable: "protectedDataUnavailable"
        case .recordingActive: "recordingActive"
        case .sendInFlight: "sendInFlight"
        case .notFinalized: "notFinalized"
        case .audioUnreadable: "audioUnreadable"
        case .tooLarge: "tooLarge"
        case .transport: "transport"
        case .rejected(let code, let retryable): "rejected(\(code.rawValue), retryable: \(retryable))"
        case .invalidResponse: "invalidResponse"
        case .deliveryNotRecorded: "deliveryNotRecorded"
        }
    }
}
