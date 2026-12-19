import CryptoKit
import Foundation

/// The phone side of the capture delivery protocol. The single definition of
/// the wire contract is `receiver/protocol/PROTOCOL.md`; its examples live in
/// `receiver/protocol/fixtures.json`, which both test suites read.
public enum DeliveryProtocol {
    public static let version = 1
    public static let maxBodyBytes = 16 * 1024 * 1024
    public static let mediaType = "audio/mp4"

    public enum ReceiverCode: String, Sendable {
        case invalidRequest = "invalid_request"
        case unauthenticated, forbidden, conflict
        case noteCollision = "note_collision"
        case lengthRequired = "length_required"
        case tooLarge = "too_large"
        case unsupportedMediaType = "unsupported_media_type"
        case digestMismatch = "digest_mismatch"
        case internalError = "internal_error"
        case stateCorrupt = "state_corrupt"
        case processingFailed = "processing_failed"
        case busy
        case engineUnavailable = "engine_unavailable"
        case unknown = "unknownReceiverCode"
    }

    /// Builds the PUT for one capture. `endpoint` is the receiver's HTTPS base
    /// URL. The body is not attached: the transport uploads it, which also
    /// sets Content-Length.
    public static func request(endpoint: URL, capture: CaptureIdentity, body: Data) -> URLRequest {
        request(endpoint: endpoint, capture: capture, digest: sha256Hex(body))
    }

    /// Builds the same wire request from the durable queued digest, without
    /// rereading audio when a background task is retried.
    public static func request(endpoint: URL, capture: CaptureIdentity, digest: String) -> URLRequest {
        let url = endpoint
            .appendingPathComponent("v1", isDirectory: true)
            .appendingPathComponent("captures", isDirectory: true)
            .appendingPathComponent(capture.wireID, isDirectory: false)
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue(mediaType, forHTTPHeaderField: "Content-Type")
        request.setValue(String(version), forHTTPHeaderField: "Quicknote-Protocol")
        request.setValue(capture.wireTime, forHTTPHeaderField: "Quicknote-Capture-Time")
        request.setValue(digest, forHTTPHeaderField: "Quicknote-Content-SHA256")
        return request
    }

    /// Classifies a reply to the capture that was sent.
    public static func outcome(capture: CaptureIdentity, sentDigest: String, statusCode: Int, body: Data) -> DeliveryOutcome {
        guard let reply = try? JSONDecoder().decode(Reply.self, from: body), reply.protocolVersion == version else {
            return .invalidResponse
        }
        switch (statusCode, reply.status) {
        case (200, "completed"):
            guard reply.captureId == capture.wireID,
                  reply.contentSHA256 == sentDigest,
                  reply.note == capture.noteName else { return .invalidResponse }
            return .completed(note: capture.noteName)
        case (400...599, "failed"):
            guard let code = reply.error, let retryable = reply.retryable,
                  reply.captureId == nil || reply.captureId == capture.wireID else { return .invalidResponse }
            return .failed(code: ReceiverCode(rawValue: code) ?? .unknown, retryable: retryable)
        default:
            return .invalidResponse
        }
    }

    private struct Reply: Decodable {
        let protocolVersion: Int
        let status: String
        let captureId: String?
        let contentSHA256: String?
        let note: String?
        let error: String?
        let retryable: Bool?

        enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol", status, captureId, contentSHA256, note, error, retryable
        }
    }

    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }
}

extension CaptureIdentity {
    /// Canonical lowercase UUID, the receiver's capture id and note name stem.
    public var wireID: String { id.uuidString.lowercased() }

    /// UTC wall-clock start, whole seconds.
    public var wireTime: String {
        capturedAt.formatted(Date.ISO8601FormatStyle(timeZone: .gmt))
    }

    public var noteName: String { wireID + ".md" }
}

/// What one delivery attempt established. Only `completed` means the
/// receiver published the capture's Markdown note.
public enum DeliveryOutcome: Equatable, Sendable {
    case completed(note: String)
    case failed(code: DeliveryProtocol.ReceiverCode, retryable: Bool)
    /// Not a reply this protocol defines for this capture, including a
    /// success that names another capture, digest or note.
    case invalidResponse
}

/// A capture's stable identity: its recording UUID and wall-clock start.
public struct CaptureIdentity: Equatable, Hashable, Codable, Sendable {
    public let id: UUID
    public let capturedAt: Date

    public init(id: UUID, capturedAt: Date) {
        self.id = id
        self.capturedAt = capturedAt
    }
}
