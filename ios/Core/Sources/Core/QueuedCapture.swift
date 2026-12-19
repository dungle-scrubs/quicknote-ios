import Foundation

/// Metadata needed to verify a reply without reopening the protected ready
/// record. The filename carries the metadata and whether the receiver refused
/// it; only the waiting audio has weaker protection.
public struct QueuedCapture: Equatable, Sendable {
    public enum State: Sendable {
        case queued, kept
    }

    public let capture: CaptureIdentity
    public let digest: String
    public let state: State

    public var stem: String {
        "\(capture.id.uuidString)_\(Int64(capture.capturedAt.timeIntervalSince1970))_\(digest)"
    }
    var recordName: String { stem + (state == .kept ? CaptureOutbox.keptSuffix : CaptureOutbox.queuedSuffix) }

    init(capture: CaptureIdentity, digest: String, state: State = .queued) {
        self.capture = CaptureIdentity(id: capture.id, capturedAt: Date(timeIntervalSince1970: floor(capture.capturedAt.timeIntervalSince1970)))
        self.digest = digest
        self.state = state
    }

    public init?(stem: String) {
        let fields = stem.split(separator: "_")
        guard fields.count == 3, let id = UUID(uuidString: String(fields[0])),
              let seconds = Int64(fields[1]), fields[2].count == 64,
              fields[2].allSatisfy({ "0123456789abcdef".contains($0) }) else { return nil }
        self.init(capture: CaptureIdentity(id: id, capturedAt: Date(timeIntervalSince1970: TimeInterval(seconds))), digest: String(fields[2]))
    }

    init?(recordName: String) {
        let state: State
        let suffix: String
        if recordName.hasSuffix(CaptureOutbox.queuedSuffix) {
            state = .queued
            suffix = CaptureOutbox.queuedSuffix
        } else if recordName.hasSuffix(CaptureOutbox.keptSuffix) {
            state = .kept
            suffix = CaptureOutbox.keptSuffix
        } else {
            return nil
        }
        guard let record = Self(stem: String(recordName.dropLast(suffix.count))) else { return nil }
        self.init(capture: record.capture, digest: record.digest, state: state)
    }
}
