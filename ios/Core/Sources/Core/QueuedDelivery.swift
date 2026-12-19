import Foundation

/// The file-upload boundary implemented by the process's one background session.
@MainActor
public protocol BackgroundDeliverySession: AnyObject {
    func queuedCaptureIDs() async -> Set<UUID>
    func enqueue(_ request: URLRequest, file: URL, record: QueuedCapture, earliestBeginDate: Date?)
}

public enum FirstAttemptOutcome: Sendable {
    case completed
    case failed(SendFailure)
    case backgroundTimeExpired
}

public enum BackgroundDeliveryReply: Sendable {
    case http(statusCode: Int, body: Data)
    case transportFailure
    case noResponse
}

public enum HandoffFailureCategory: String, Error, Sendable {
    case storage, waitingCopy, queueRecovery, audioUnreadable
}

public enum HandoffEvent: Equatable, Sendable {
    case queued(UUID)
    case retryScheduled(UUID, Date)
    case completed(UUID)
    case waitingCopyDeleted(UUID)
    case kept(UUID, code: DeliveryProtocol.ReceiverCode)
    case failed(UUID?, category: HandoffFailureCategory)
    case migrationScanned(unqueued: Int, alreadyQueued: Int, delivered: Int)
    case migrationQueued([UUID])
}

/// Durable hand-off and reply handling. No retry reopens the recording: it
/// uses the waiting copy and the metadata published before the first task.
@MainActor
public final class QueuedDelivery {
    public nonisolated static let refreshIdentifier = "org.quicknote.capture.refresh"

    private let outbox: CaptureOutbox
    private let endpoint: URL?
    private let session: any BackgroundDeliverySession
    private let event: (HandoffEvent) -> Void
    private var enqueued: Set<UUID> = []
    private static let retryDelay: TimeInterval = 60

    public init(outbox: CaptureOutbox, endpoint: URL?, session: any BackgroundDeliverySession,
                event: @escaping (HandoffEvent) -> Void = { _ in }) {
        self.outbox = outbox
        self.endpoint = endpoint
        self.session = session
        self.event = event
    }

    public func receive(record: QueuedCapture, reply: BackgroundDeliveryReply) throws {
        let captureID = record.capture.id
        enqueued.remove(captureID)
        guard outbox.hasQueuedRecord(for: record) else { return }
        if outbox.hasDeliveredRecord(for: captureID) {
            try deleteCopy(record)
            return
        }
        switch reply {
        case .http(let statusCode, let body):
            switch DeliveryProtocol.outcome(capture: record.capture, sentDigest: record.digest, statusCode: statusCode, body: body) {
            case .completed(let note):
                do { try outbox.markDelivered(record.capture, note: note) }
                catch CaptureOutbox.OutboxError.alreadyRecorded {
                    guard outbox.hasDeliveredRecord(for: captureID) else { throw CaptureOutbox.OutboxError.alreadyRecorded }
                }
                event(.completed(captureID))
                try deleteCopy(record)
            case .failed(let code, let retryable):
                if retryable {
                    enqueue(record, earliestBeginDate: Date().addingTimeInterval(Self.retryDelay))
                } else {
                    try outbox.keep(record)
                    event(.kept(captureID, code: code))
                }
            case .invalidResponse:
                event(.failed(captureID, category: .queueRecovery))
            }
        case .transportFailure:
            enqueue(record, earliestBeginDate: Date().addingTimeInterval(Self.retryDelay))
        case .noResponse:
            event(.failed(captureID, category: .queueRecovery))
        }
    }

    /// Every launch reconnects to system tasks before filling gaps. Copies
    /// whose delivery record already exists are cleaned up, never re-sent.
    public func rearm() async throws {
        let active = await session.queuedCaptureIDs()
        try Task.checkCancellation()
        guard FileManager.default.fileExists(atPath: outbox.directory.path) else { return }
        for record in try outbox.queuedCaptures() {
            try Task.checkCancellation()
            if outbox.hasDeliveredRecord(for: record.capture.id) {
                try deleteCopy(record)
            } else if record.state == .queued, !active.contains(record.capture.id), !enqueued.contains(record.capture.id),
                      outbox.hasWaitingCopy(for: record) {
                enqueue(record, earliestBeginDate: nil)
            }
        }
    }

    @discardableResult
    public func handoff(_ capture: CaptureIdentity, source: HeldReadSource?, after outcome: FirstAttemptOutcome) throws -> Bool {
        if case .completed = outcome { return false }
        if case .failed(.notConfigured) = outcome { return false }
        guard endpoint != nil, let source else { return false }
        if outbox.hasDeliveredRecord(for: capture.id) { return false }
        if case .failed(.rejected(let code, retryable: false)) = outcome {
            // The receiver refused these bytes. Keep them now, with no
            // waiting copy, so no later migration uploads them once more.
            do { try outbox.markKept(capture, body: source.readAll()) }
            catch {
                event(.failed(capture.id, category: .storage))
                return false
            }
            event(.kept(capture.id, code: code))
            return false
        }
        if enqueued.contains(capture.id) { return true }
        let record = try outbox.stageWaitingCopy(capture, body: source.readAll())
        guard record.state == .queued else { return false }
        enqueue(record, earliestBeginDate: nil)
        return true
    }

    /// Closed recordings are read only during an unlocked scan. A failed
    /// read leaves no waiting copy, so the next scan selects the capture again.
    public func migratePending(skipping: () -> UUID? = { nil }) async throws {
        let outbox = outbox
        let enqueued = enqueued
        let sending = skipping()
        let scan = try await Task.detached {
            try outbox.migrationScan(enqueued: enqueued, skipping: sending)
        }.value
        event(.migrationScanned(unqueued: scan.unqueued, alreadyQueued: scan.alreadyQueued, delivered: scan.delivered))
        var migrated: [UUID] = []
        defer { event(.migrationQueued(migrated)) }
        guard endpoint != nil else { return }
        for capture in scan.captures {
            await Task.yield()
            try Task.checkCancellation()
            guard capture.id != skipping(), !self.enqueued.contains(capture.id),
                  !outbox.hasDeliveredRecord(for: capture.id) else { continue }
            let staged = await Task.detached { () -> Result<QueuedCapture, HandoffFailureCategory> in
                let body: Data
                do { body = try outbox.audio(for: capture) }
                catch { return .failure(.audioUnreadable) }
                do { return .success(try outbox.stageWaitingCopy(capture, body: body)) }
                catch { return .failure(.waitingCopy) }
            }.value
            try Task.checkCancellation()
            switch staged {
            case .success(let record):
                if outbox.hasDeliveredRecord(for: capture.id) {
                    try deleteCopy(record)
                } else if record.state == .queued, capture.id != skipping(),
                          !self.enqueued.contains(capture.id), outbox.hasQueuedRecord(for: record) {
                    enqueue(record, earliestBeginDate: nil)
                    migrated.append(capture.id)
                }
            case .failure(let category):
                event(.failed(capture.id, category: category))
            }
        }
    }

    private func enqueue(_ record: QueuedCapture, earliestBeginDate: Date?) {
        guard let endpoint else { return }
        let request = DeliveryProtocol.request(endpoint: endpoint, capture: record.capture, digest: record.digest)
        session.enqueue(request, file: outbox.waitingURL(for: record), record: record, earliestBeginDate: earliestBeginDate)
        enqueued.insert(record.capture.id)
        if let earliestBeginDate {
            event(.retryScheduled(record.capture.id, earliestBeginDate))
        } else {
            event(.queued(record.capture.id))
        }
    }

    private func deleteCopy(_ record: QueuedCapture) throws {
        try outbox.deleteWaitingCopy(record)
        event(.waitingCopyDeleted(record.capture.id))
    }
}
