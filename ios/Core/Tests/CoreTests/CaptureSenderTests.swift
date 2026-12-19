import Core
import Foundation
import Testing

/// Transport double at the network boundary: records what was uploaded and
/// answers with scripted replies.
private actor ScriptedTransport: DeliveryTransport {
    enum Reply {
        case http(Int, Data)
        case connectionLost
        case gated(AsyncStream<Void>, Int, Data)
    }

    var replies: [Reply]
    private(set) var uploads: [(request: URLRequest, body: Data)] = []

    init(_ replies: [Reply]) { self.replies = replies }

    func upload(_ request: URLRequest, body: Data) async throws -> (statusCode: Int, body: Data) {
        uploads.append((request, body))
        switch replies.removeFirst() {
        case .http(let status, let data):
            return (status, data)
        case .connectionLost:
            throw URLError(.networkConnectionLost)
        case .gated(let gate, let status, let data):
            for await _ in gate { break }
            return (status, data)
        }
    }
}

private let endpoint = URL(string: "https://receiver.example-tailnet.ts.net")!
private let ready = SendConditions(appActive: true, protectedDataAvailable: true, recordingActive: false)
private let noteName = "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13.md"
private let completedBody = Data(#"""
{"protocol": 1, "status": "completed", "captureId": "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13",
 "contentSHA256": "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
 "note": "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13.md"}
"""#.utf8)

private func finalizedOutbox() throws -> OutboxFiles {
    let files = try OutboxFiles()
    try files.recorderWrote(fixedCapture.id)
    try files.outbox.markFinalized(fixedCapture)
    return files
}

@Suite struct ReceiverEndpointTests {
    @Test func plainHTTPSBaseURLIsTheOnlyConfiguredEndpoint() {
        #expect(ReceiverEndpoint.parse("https://receiver.example-tailnet.ts.net")?.absoluteString
                == "https://receiver.example-tailnet.ts.net")
    }

    @Test(arguments: [
        nil, "", "   ", "$(QUICKNOTE_RECEIVER_URL)", "http://receiver.example-tailnet.ts.net",
        "https://user:secret@receiver.example-tailnet.ts.net", "https://receiver.example-tailnet.ts.net?x=1",
        "https://receiver.example-tailnet.ts.net#f", "https://", "receiver.example-tailnet.ts.net",
    ] as [String?])
    func anythingElseIsNotConfigured(raw: String?) {
        #expect(ReceiverEndpoint.parse(raw) == nil)
    }
}

@Suite struct CaptureSenderTests {
    @Test func verifiedCompletionMarksTheCaptureDeliveredAndKeepsItsAudio() async throws {
        let files = try finalizedOutbox(); defer { files.clean() }
        let transport = ScriptedTransport([.http(200, completedBody)])
        let sender = CaptureSender(outbox: files.outbox, endpoint: endpoint, transport: transport)

        let result = await sender.send(fixedCapture, request: .manual(ready))

        #expect(result == .success(noteName))
        #expect(try files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .delivered(note: noteName))])
        #expect(try Data(contentsOf: files.outbox.audioURL(for: fixedCapture.id)) == Data("abc".utf8))
        let uploads = await transport.uploads
        #expect(uploads.map(\.body) == [Data("abc".utf8)])
        #expect(uploads.first?.request.value(forHTTPHeaderField: "Quicknote-Content-SHA256")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
    }

    enum Precondition: String, CaseIterable {
        case noEndpoint, appInactive, protectedDataLocked, recording, notFinalized
    }

    @Test(arguments: Precondition.allCases)
    func sendFailsClosedBeforeReadingOrUploadingAnything(missing: Precondition) async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        try files.recorderWrote(fixedCapture.id)
        if missing != .notFinalized { try files.outbox.markFinalized(fixedCapture) }
        var conditions = ready
        switch missing {
        case .appInactive: conditions.appActive = false
        case .protectedDataLocked: conditions.protectedDataAvailable = false
        case .recording: conditions.recordingActive = true
        case .noEndpoint, .notFinalized: break
        }
        let transport = ScriptedTransport([.http(200, completedBody)])
        let sender = CaptureSender(outbox: files.outbox, endpoint: missing == .noEndpoint ? nil : endpoint, transport: transport)

        let result = await sender.send(fixedCapture, request: .manual(conditions))

        let expected: [Precondition: SendFailure] = [
            .noEndpoint: .notConfigured, .appInactive: .appNotActive, .protectedDataLocked: .protectedDataUnavailable,
            .recording: .recordingActive, .notFinalized: .notFinalized,
        ]
        #expect(result == .failure(expected[missing]!))
        #expect(await transport.uploads.isEmpty)
        #expect(try Data(contentsOf: files.outbox.audioURL(for: fixedCapture.id)) == Data("abc".utf8))
    }

    @Test func everyUnsuccessfulAttemptLeavesThePendingCaptureForRetryUntilCompletion() async throws {
        let files = try finalizedOutbox(); defer { files.clean() }
        let otherCapture = Data(String(decoding: completedBody, as: UTF8.self)
            .replacingOccurrences(of: "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13", with: "00000000-0000-4000-8000-000000000000").utf8)
        let processingFailed = Data(#"{"protocol": 1, "status": "failed", "captureId": "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13", "error": "processing_failed", "retryable": true}"#.utf8)
        let transport = ScriptedTransport([
            .connectionLost, .http(200, otherCapture), .http(502, processingFailed), .http(200, completedBody),
        ])
        let sender = CaptureSender(outbox: files.outbox, endpoint: endpoint, transport: transport)
        let pending = [OutboxEntry(capture: fixedCapture, state: .pending)]

        #expect(await sender.send(fixedCapture, request: .manual(ready)) == .failure(.transport))
        #expect(try files.outbox.entries() == pending)
        #expect(await sender.send(fixedCapture, request: .manual(ready)) == .failure(.invalidResponse))
        #expect(try files.outbox.entries() == pending)
        #expect(await sender.send(fixedCapture, request: .manual(ready)) == .failure(.rejected(code: .processingFailed, retryable: true)))
        #expect(try files.outbox.entries() == pending)
        #expect(await sender.send(fixedCapture, request: .manual(ready)) == .success(noteName))
        #expect(try files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .delivered(note: noteName))])
        #expect(await transport.uploads.map(\.body) == Array(repeating: Data("abc".utf8), count: 4))
    }

    @Test func secondSendWhileOneIsInFlightIsRefused() async throws {
        let files = try finalizedOutbox(); defer { files.clean() }
        let (gate, open) = AsyncStream<Void>.makeStream()
        let transport = ScriptedTransport([.gated(gate, 200, completedBody), .http(200, completedBody)])
        let sender = CaptureSender(outbox: files.outbox, endpoint: endpoint, transport: transport)
        let first = Task { await sender.send(fixedCapture, request: .manual(ready)) }
        while await transport.uploads.isEmpty { await Task.yield() }

        let second = await sender.send(fixedCapture, request: .manual(ready))

        #expect(second == .failure(.sendInFlight))
        open.yield()
        #expect(await first.value == .success(noteName))
        #expect(await transport.uploads.count == 1)
    }

    /// The locked phone is the point of the automatic variant: by-path reads
    /// and record lookups both fail there, so it must use neither. Removing
    /// the files reproduces that on macOS while the held descriptor still
    /// reads the bytes.
    @Test func automaticVariantReadsOnlyThroughTheHeldDescriptor() async throws {
        let files = try finalizedOutbox(); defer { files.clean() }
        let source = try heldSource(on: files)
        try FileManager.default.removeItem(at: files.outbox.audioURL(for: fixedCapture.id))
        try FileManager.default.removeItem(at: files.directory.appendingPathComponent(fixedCapture.id.uuidString + ".ready.json"))
        let transport = ScriptedTransport([.http(200, completedBody)])
        let sender = CaptureSender(outbox: files.outbox, endpoint: endpoint, transport: transport)

        let result = await sender.send(fixedCapture, request: .automatic(source))

        #expect(result == .success(noteName))
        #expect(await transport.uploads.map(\.body) == [Data("abc".utf8)])
        #expect(FileManager.default.fileExists(atPath: files.directory.appendingPathComponent(fixedCapture.id.uuidString + ".delivered.json").path))
        source.close()
    }

    @Test func automaticVariantWithoutAnEndpointFailsClosedBeforeReadingAnything() async throws {
        let files = try finalizedOutbox(); defer { files.clean() }
        let source = try heldSource(on: files)
        let transport = ScriptedTransport([.http(200, completedBody)])
        let sender = CaptureSender(outbox: files.outbox, endpoint: nil, transport: transport)

        let result = await sender.send(fixedCapture, request: .automatic(source))

        #expect(result == .failure(.notConfigured))
        #expect(await transport.uploads.isEmpty)
        source.close()
    }

    @Test func failedAutomaticAttemptLeavesThePendingCaptureForARetryUntilCompletion() async throws {
        let files = try finalizedOutbox(); defer { files.clean() }
        let source = try heldSource(on: files)
        let transport = ScriptedTransport([.connectionLost, .http(200, completedBody)])
        let sender = CaptureSender(outbox: files.outbox, endpoint: endpoint, transport: transport)
        let pending = [OutboxEntry(capture: fixedCapture, state: .pending)]

        #expect(await sender.send(fixedCapture, request: .automatic(source)) == .failure(.transport))
        #expect(try files.outbox.entries() == pending)
        #expect(await sender.send(fixedCapture, request: .automatic(source)) == .success(noteName))
        #expect(try files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .delivered(note: noteName))])
        source.close()
    }
}

/// One read descriptor on the capture's audio file, as the recorder chain
/// holds it during recording.
private func heldSource(on files: OutboxFiles) throws -> HeldReadSource {
    guard let source = HeldReadSource(path: files.outbox.audioURL(for: fixedCapture.id).path) else {
        throw CocoaError(.fileReadNoSuchFile)
    }
    return source
}
