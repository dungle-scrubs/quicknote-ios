import Foundation

/// Uploads one request body and returns the receiver's reply. The production
/// implementation is URLSession over verified HTTPS.
public protocol DeliveryTransport: Sendable {
    func upload(_ request: URLRequest, body: Data) async throws -> (statusCode: Int, body: Data)
}

public enum ReceiverEndpoint {
    /// Parses the configured receiver base URL. Anything other than a plain
    /// `https://host[:port][/path]` is treated as not configured.
    public static func parse(_ raw: String?) -> URL? {
        guard let raw, let components = URLComponents(string: raw),
              components.scheme == "https",
              let host = components.host, !host.isEmpty,
              components.user == nil, components.password == nil,
              components.query == nil, components.fragment == nil else { return nil }
        return components.url
    }
}

/// App state a manual Send attests, read by the caller at the moment of Send.
public struct SendConditions: Equatable, Sendable {
    public var appActive: Bool
    public var protectedDataAvailable: Bool
    public var recordingActive: Bool

    public init(appActive: Bool, protectedDataAvailable: Bool, recordingActive: Bool) {
        self.appActive = appActive
        self.protectedDataAvailable = protectedDataAvailable
        self.recordingActive = recordingActive
    }
}

/// One Send's guard set and read path, carried as part of the request. A
/// manual Send attests the app conditions and reads by path; the automatic
/// variant attests no app conditions - it is allowed while the app is
/// inactive and the phone is locked - and reads only through the read
/// descriptor held since recording, which only the recorder chain's
/// confirmed finalization can produce. No call lies about its conditions.
public enum SendRequest: Sendable {
    case manual(SendConditions)
    case automatic(HeldReadSource)
}

/// Why a Send did not complete. Every case leaves the capture and its audio
/// in place; a pending capture stays pending for an explicit Retry.
public enum SendFailure: Error, Equatable, Sendable {
    case notConfigured
    case appNotActive
    case protectedDataUnavailable
    case recordingActive
    case sendInFlight
    case notFinalized
    case audioUnreadable
    case tooLarge
    case transport
    case rejected(code: DeliveryProtocol.ReceiverCode, retryable: Bool)
    case invalidResponse
    case deliveryNotRecorded
}

/// The one sender for manual and automatic Sends. One Send runs at a time,
/// so a manual Send and an automatic one never overlap.
public actor CaptureSender {
    private let outbox: CaptureOutbox
    private let endpoint: URL?
    private let transport: any DeliveryTransport
    private var inFlight = false

    public init(outbox: CaptureOutbox, endpoint: URL?, transport: any DeliveryTransport) {
        self.outbox = outbox
        self.endpoint = endpoint
        self.transport = transport
    }

    public nonisolated var isConfigured: Bool { endpoint != nil }

    /// Returns the published note's name once the receiver has verifiably
    /// published it.
    public func send(_ capture: CaptureIdentity, request: SendRequest) async -> Result<String, SendFailure> {
        guard let endpoint else { return .failure(.notConfigured) }
        switch request {
        case .manual(let conditions):
            guard conditions.appActive else { return .failure(.appNotActive) }
            guard conditions.protectedDataAvailable else { return .failure(.protectedDataUnavailable) }
            guard !conditions.recordingActive else { return .failure(.recordingActive) }
        case .automatic:
            // The automatic variant attests no app conditions: it is allowed
            // while the app is inactive and the phone is locked.
            break
        }
        // The actor is reentrant across the upload's suspension, so the flag
        // is what keeps one Send at a time. It is set before the first await.
        guard !inFlight else { return .failure(.sendInFlight) }
        inFlight = true
        defer { inFlight = false }
        let body: Data
        switch request {
        case .manual:
            // A ready record is the only way a file becomes sendable; the file's
            // existence alone never is.
            let entry: OutboxEntry?
            do {
                entry = try outbox.entries().first { $0.capture == capture }
            } catch {
                return .failure(.audioUnreadable)
            }
            switch entry?.state {
            case nil:
                return .failure(.notFinalized)
            case .delivered(let note):
                return .success(note)
            case .pending:
                break
            }
            do {
                body = try outbox.audio(for: capture)
            } catch CaptureOutbox.OutboxError.tooLarge {
                return .failure(.tooLarge)
            } catch {
                return .failure(.audioUnreadable)
            }
        case .automatic(let source):
            // The recorder chain confirmed this capture's finalization in
            // this process, so no record is consulted: while the phone is
            // locked the ready record itself cannot be read back. The bytes
            // come through the descriptor held since recording, which stays
            // readable after the recorder closed the file.
            do {
                body = try source.readAll()
            } catch CaptureOutbox.OutboxError.tooLarge {
                return .failure(.tooLarge)
            } catch {
                return .failure(.audioUnreadable)
            }
        }
        let request = DeliveryProtocol.request(endpoint: endpoint, capture: capture, body: body)
        let reply: (statusCode: Int, body: Data)
        do {
            reply = try await transport.upload(request, body: body)
        } catch {
            return .failure(.transport)
        }
        let digest = request.value(forHTTPHeaderField: "Quicknote-Content-SHA256") ?? ""
        switch DeliveryProtocol.outcome(capture: capture, sentDigest: digest, statusCode: reply.statusCode, body: reply.body) {
        case .completed(let note):
            do {
                try outbox.markDelivered(capture, note: note)
            } catch {
                return .failure(.deliveryNotRecorded)
            }
            return .success(note)
        case .failed(let code, let retryable):
            return .failure(.rejected(code: code, retryable: retryable))
        case .invalidResponse:
            return .failure(.invalidResponse)
        }
    }
}
