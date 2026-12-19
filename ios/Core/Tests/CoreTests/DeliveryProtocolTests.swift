import Core
import Foundation
import Testing

/// The shared wire fixtures in receiver/protocol, also checked by the receiver's tests.
struct WireFixtures {
    struct Request: Decodable {
        let method: String
        let path: String
        let captureId: String
        let capturedAt: String
        let capturedAtUnixSeconds: Int
        let bodyUTF8: String
        let headers: [String: String]
    }

    struct Reply: Decodable {
        let name: String?
        let status: Int
        let body: JSONValue

        var backgroundReply: BackgroundDeliveryReply { .http(statusCode: status, body: body.data) }
    }

    let protocolVersion: Int
    let maxBodyBytes: Int
    let request: Request
    let completed: Reply
    let notCompleted: [Reply]
    let failures: [Reply]

    static let shared: WireFixtures = {
        let url = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("receiver/protocol/fixtures.json")
        let data = try! Data(contentsOf: url)
        return try! JSONDecoder().decode(WireFixtures.self, from: data)
    }()

    var capture: CaptureIdentity {
        CaptureIdentity(
            id: UUID(uuidString: request.captureId)!,
            capturedAt: Date(timeIntervalSince1970: TimeInterval(request.capturedAtUnixSeconds))
        )
    }

    var body: Data { Data(request.bodyUTF8.utf8) }
}

extension WireFixtures: Decodable {
    enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol", maxBodyBytes, request, completed, notCompleted, failures
    }
}

/// Raw JSON, so fixture bodies are re-encoded byte-for-byte as response data.
enum JSONValue: Decodable, Encodable {
    case object([String: JSONValue]), array([JSONValue]), string(String), number(Double), bool(Bool), null

    init(from decoder: any Decoder) throws {
        let c = try decoder.singleValueContainer()
        if c.decodeNil() { self = .null }
        else if let v = try? c.decode(Bool.self) { self = .bool(v) }
        else if let v = try? c.decode(Double.self) { self = .number(v) }
        else if let v = try? c.decode(String.self) { self = .string(v) }
        else if let v = try? c.decode([JSONValue].self) { self = .array(v) }
        else { self = .object(try c.decode([String: JSONValue].self)) }
    }

    func encode(to encoder: any Encoder) throws {
        var c = encoder.singleValueContainer()
        switch self {
        case .object(let v): try c.encode(v)
        case .array(let v): try c.encode(v)
        case .string(let v): try c.encode(v)
        case .number(let v): try c.encode(v)
        case .bool(let v): try c.encode(v)
        case .null: try c.encodeNil()
        }
    }

    var data: Data { try! JSONEncoder().encode(self) }
}

@Suite struct DeliveryProtocolTests {
    let fixtures = WireFixtures.shared
    let endpoint = URL(string: "https://receiver.example-tailnet.ts.net")!

    @Test func requestMatchesTheSharedWireFixture() throws {
        let request = DeliveryProtocol.request(endpoint: endpoint, capture: fixtures.capture, body: fixtures.body)

        #expect(request.httpMethod == fixtures.request.method)
        #expect(request.url?.absoluteString == "https://receiver.example-tailnet.ts.net" + fixtures.request.path)
        #expect(request.allHTTPHeaderFields == fixtures.request.headers)
        #expect(request.httpBody == nil)
        #expect(DeliveryProtocol.version == fixtures.protocolVersion)
        #expect(DeliveryProtocol.maxBodyBytes == fixtures.maxBodyBytes)
    }

    private func outcome(_ reply: WireFixtures.Reply) -> DeliveryOutcome {
        DeliveryProtocol.outcome(
            capture: fixtures.capture,
            sentDigest: fixtures.request.headers["Quicknote-Content-SHA256"]!,
            statusCode: reply.status,
            body: reply.body.data
        )
    }

    @Test func exactCompletionNamesTheFullUUIDNote() {
        #expect(outcome(fixtures.completed) == .completed(note: "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13.md"))
    }

    @Test(arguments: WireFixtures.shared.notCompleted.map(\.name!))
    func anythingElseLeavesTheCapturePending(name: String) {
        let reply = fixtures.notCompleted.first { $0.name == name }!
        #expect(outcome(reply) == .invalidResponse)
    }

    @Test func typedFailuresAreReportedWithTheirRetryability() {
        #expect(fixtures.failures.map(outcome) == [
            .failed(code: .conflict, retryable: false),
            .failed(code: .processingFailed, retryable: true),
            .failed(code: .busy, retryable: true),
            .failed(code: .forbidden, retryable: false),
        ])
    }

    @Test func anUnknownReceiverCodeCannotEscapeIntoPublicLogs() {
        let outcome = DeliveryProtocol.outcome(
            capture: fixtures.capture, sentDigest: "ab", statusCode: 400,
            body: Data(#"{"protocol":1,"status":"failed","error":"unrecognized-code","retryable":false}"#.utf8)
        )

        #expect(outcome == .failed(code: .unknown, retryable: false))
    }

    @Test func nonProtocolReplyIsInvalid() {
        let html = DeliveryProtocol.outcome(
            capture: fixtures.capture, sentDigest: "ab", statusCode: 502, body: Data("<html>bad gateway</html>".utf8)
        )
        #expect(html == .invalidResponse)
    }
}
