import Core
import Darwin
import Foundation
import Testing

@MainActor
private final class FakeBackgroundSession: BackgroundDeliverySession {
    struct Upload {
        let request: URLRequest
        let file: URL
        let record: QueuedCapture
        var captureID: UUID { record.capture.id }
        let earliestBeginDate: Date?
    }
    var uploads: [Upload] = []
    var active: Set<UUID> = []
    var listing: (() -> Void)?

    func queuedCaptureIDs() async -> Set<UUID> {
        let snapshot = active
        listing?()
        return snapshot
    }

    func enqueue(_ request: URLRequest, file: URL, record: QueuedCapture, earliestBeginDate: Date?) {
        uploads.append(Upload(request: request, file: file, record: record, earliestBeginDate: earliestBeginDate))
        active.insert(record.capture.id)
    }
}

@Suite @MainActor struct QueuedDeliveryTests {
    @Test func refreshIdentifierMatchesTheAppPermittedIdentifiers() throws {
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
        let data = try Data(contentsOf: root.appendingPathComponent("Config/App-Info.plist"))
        let plist = try #require(PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])

        #expect(plist["BGTaskSchedulerPermittedIdentifiers"] as? [String] == [QueuedDelivery.refreshIdentifier])
    }

    @Test(arguments: [FirstAttemptOutcome.failed(.transport), .failed(.rejected(code: .busy, retryable: true)),
                      .failed(.sendInFlight), .backgroundTimeExpired])
    func failedFirstAttemptHandsTheHeldBytesToTheBackgroundSession(outcome: FirstAttemptOutcome) throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try FileManager.default.removeItem(at: fixture.files.outbox.audioURL(for: fixedCapture.id))

        #expect(try fixture.queue.handoff(fixedCapture, source: fixture.source, after: outcome))

        let upload = try #require(fixture.session.uploads.first)
        #expect(try Data(contentsOf: upload.file) == Data("abc".utf8))
        #expect(upload.captureID == fixedCapture.id)
        #expect(upload.request.httpMethod == "PUT")
        #expect(upload.request.value(forHTTPHeaderField: "Quicknote-Content-SHA256")
                == "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
        #expect(upload.earliestBeginDate == nil)
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test func nonRetryableFirstReplyIsKeptAtOnceWithoutAWaitingCopySoNoMigrationUploadsIt() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }

        #expect(try !fixture.queue.handoff(fixedCapture, source: fixture.source,
                                          after: .failed(.rejected(code: .conflict, retryable: false))))

        let records = try fixture.files.outbox.queuedCaptures()
        #expect(records.map(\.state) == [.kept])
        #expect(records.map(\.capture) == [fixedCapture])
        #expect(records.map(\.digest) == ["ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad"])
        #expect(records.allSatisfy { !fixture.files.outbox.hasWaitingCopy(for: $0) })
        #expect(fixture.session.uploads.isEmpty)
        #expect(fixture.events.values == [.kept(fixedCapture.id, code: .conflict)])
        let session = FakeBackgroundSession()
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session,
                                       event: { fixture.events.values.append($0) })

        try await relaunched.rearm()
        try await relaunched.migratePending()

        #expect(session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().count == 1)
        #expect(fixture.events.values == [.kept(fixedCapture.id, code: .conflict),
                                          .migrationScanned(unqueued: 0, alreadyQueued: 1, delivered: 0), .migrationQueued([])])
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test func migrationQueuesPendingCapturesOfBothVersionsButNotDeliveredQueuedOrUnfinalizedFiles() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let old = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt.addingTimeInterval(10))
        let new = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt.addingTimeInterval(20))
        let delivered = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt.addingTimeInterval(30))
        for capture in [old, new, delivered] {
            try fixture.files.recorderWrote(capture.id, bytes: "pending")
            try fixture.files.outbox.markFinalized(capture)
        }
        try fixture.files.markLegacyFinalized(old)
        try fixture.files.outbox.markDelivered(delivered, note: delivered.noteName)
        try fixture.files.recorderWrote(UUID(), bytes: "never finalized")
        let session = FakeBackgroundSession()
        let events = HandoffEvents()
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session,
                                       event: { events.values.append($0) })

        try await relaunched.migratePending()
        try await relaunched.migratePending()

        #expect(session.uploads.map(\.captureID) == [new.id, old.id])
        #expect(try session.uploads.map { try Data(contentsOf: $0.file) } == [Data("pending".utf8), Data("pending".utf8)])
        #expect(try fixture.files.outbox.queuedCaptures().count == 3)
        #expect(events.values == [.migrationScanned(unqueued: 2, alreadyQueued: 1, delivered: 1),
                                 .queued(new.id), .queued(old.id), .migrationQueued([new.id, old.id]),
                                 .migrationScanned(unqueued: 0, alreadyQueued: 3, delivered: 1), .migrationQueued([])])
    }

    @Test func migrationSkipsAnUnreadableCaptureAndSelectsItAgainOnTheNextScan() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try FileManager.default.removeItem(at: fixture.files.outbox.audioURL(for: fixedCapture.id))

        try await fixture.queue.migratePending()

        #expect(fixture.session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(fixture.events.values == [.migrationScanned(unqueued: 1, alreadyQueued: 0, delivered: 0),
                                          .failed(fixedCapture.id, category: .audioUnreadable), .migrationQueued([])])
        try fixture.files.recorderWrote(fixedCapture.id)
        fixture.events.values = []

        try await fixture.queue.migratePending()

        #expect(fixture.session.uploads.map(\.captureID) == [fixedCapture.id])
        #expect(fixture.events.values == [.migrationScanned(unqueued: 1, alreadyQueued: 0, delivered: 0),
                                          .queued(fixedCapture.id), .migrationQueued([fixedCapture.id])])
    }

    @Test func migrationSkipsTheCaptureBeingSentAndQueuesItOnALaterScan() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }

        try await fixture.queue.migratePending(skipping: { fixedCapture.id })

        #expect(fixture.session.uploads.isEmpty)
        #expect(fixture.events.values == [.migrationScanned(unqueued: 1, alreadyQueued: 0, delivered: 0), .migrationQueued([])])
        try await fixture.queue.migratePending()
        #expect(fixture.session.uploads.map(\.captureID) == [fixedCapture.id])
    }

    @Test func migrationRechecksTheCaptureBeingSentAfterTheScanListedIt() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        var sending: UUID?
        let queue = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: fixture.session,
                                   event: { event in
                                       fixture.events.values.append(event)
                                       // The first attempt starts once the scan has listed the capture.
                                       if case .migrationScanned = event { sending = fixedCapture.id }
                                   })

        try await queue.migratePending(skipping: { sending })

        #expect(fixture.session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(fixture.events.values == [.migrationScanned(unqueued: 1, alreadyQueued: 0, delivered: 0), .migrationQueued([])])
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: fixture.session)
        try await relaunched.migratePending()
        #expect(fixture.session.uploads.map(\.captureID) == [fixedCapture.id])
    }

    @Test func migrationCancellationStopsBeforeTheNextCapture() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        let newer = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt.addingTimeInterval(10))
        try fixture.files.recorderWrote(newer.id)
        try fixture.files.outbox.markFinalized(newer)
        var operation: Task<Void, any Error>?
        let queue = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: fixture.session,
                                   event: { event in
                                       fixture.events.values.append(event)
                                       if case .queued = event { operation?.cancel() }
                                   })
        let task = Task { try await queue.migratePending() }
        operation = task

        await #expect(throws: CancellationError.self) { try await task.value }

        #expect(fixture.session.uploads.map(\.captureID) == [newer.id])
        #expect(try fixture.files.outbox.queuedCaptures().map { $0.capture.id } == [newer.id])
        #expect(fixture.events.values.last == .migrationQueued([newer.id]))
    }

    @Test func migrationContinuesPastAnUnreadableCaptureToReadableCaptures() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        let unreadable = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt.addingTimeInterval(10))
        try fixture.files.recorderWrote(unreadable.id)
        try fixture.files.outbox.markFinalized(unreadable)
        try FileManager.default.removeItem(at: fixture.files.outbox.audioURL(for: unreadable.id))

        try await fixture.queue.migratePending()

        #expect(fixture.session.uploads.map(\.captureID) == [fixedCapture.id])
        #expect(fixture.events.values == [.migrationScanned(unqueued: 2, alreadyQueued: 0, delivered: 0),
                                         .failed(unreadable.id, category: .audioUnreadable),
                                         .queued(fixedCapture.id), .migrationQueued([fixedCapture.id])])
    }

    @Test func migrationRepairsMetadataWhoseWaitingCopyWasNeverPublished() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        try FileManager.default.removeItem(at: try #require(fixture.session.uploads.first?.file))
        let session = FakeBackgroundSession()
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session)

        try await relaunched.rearm()
        #expect(session.uploads.isEmpty)
        try await relaunched.migratePending()
        try await relaunched.rearm()
        try await relaunched.migratePending()

        #expect(session.uploads.map(\.captureID) == [fixedCapture.id])
        #expect(try Data(contentsOf: try #require(session.uploads.first?.file)) == Data("abc".utf8))
        #expect(try fixture.files.outbox.queuedCaptures().count == 1)
    }

    @Test func migrationWithoutAReceiverLeavesPendingCapturesUntouched() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        let queue = QueuedDelivery(outbox: fixture.files.outbox, endpoint: nil, session: fixture.session,
                                   event: { fixture.events.values.append($0) })

        try await queue.migratePending()

        #expect(fixture.session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
        #expect(fixture.events.values == [.migrationScanned(unqueued: 1, alreadyQueued: 0, delivered: 0), .migrationQueued([])])
    }

    @Test func migrationOfAnAbsentOutboxReportsAnEmptyScan() async throws {
        let files = try OutboxFiles(); defer { files.clean() }
        try FileManager.default.removeItem(at: files.directory)
        let session = FakeBackgroundSession()
        let events = HandoffEvents()
        let queue = QueuedDelivery(outbox: files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session,
                                   event: { events.values.append($0) })

        try await queue.migratePending()

        #expect(session.uploads.isEmpty)
        #expect(events.values == [.migrationScanned(unqueued: 0, alreadyQueued: 0, delivered: 0), .migrationQueued([])])
    }

    @Test func completedReplyMarksDeliveredDeletesTheCopyAndCanBeRepeated() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let upload = try #require(fixture.session.uploads.first)
        let reply = WireFixtures.shared.completed.backgroundReply

        try fixture.queue.receive(record: upload.record, reply: reply)
        try fixture.queue.receive(record: upload.record, reply: reply)

        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .delivered(note: fixedCapture.noteName))])
        #expect(!FileManager.default.fileExists(atPath: upload.file.path))
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(try fixture.files.outbox.audio(for: fixedCapture) == Data("abc".utf8))
        #expect(fixture.session.uploads.count == 1)
        #expect(fixture.events.values == [.queued(fixedCapture.id), .completed(fixedCapture.id), .waitingCopyDeleted(fixedCapture.id)])
    }

    @Test(arguments: [BackgroundDeliveryReply.transportFailure,
                      WireFixtures.shared.failures[2].backgroundReply])
    func retryableCompletionCreatesANewDelayedTask(reply: BackgroundDeliveryReply) throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .backgroundTimeExpired)
        fixture.session.active = []
        let before = Date()

        try fixture.queue.receive(record: try #require(fixture.session.uploads.first?.record), reply: reply)

        #expect(fixture.session.uploads.count == 2)
        let retry = try #require(fixture.session.uploads.last)
        #expect(try #require(retry.earliestBeginDate) >= before.addingTimeInterval(60))
        #expect(retry.file == fixture.session.uploads.first?.file)
        #expect(fixture.events.values == [.queued(fixedCapture.id), .retryScheduled(fixedCapture.id, try #require(retry.earliestBeginDate))])
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test(arguments: [
        WireFixtures.shared.failures[0].backgroundReply,
        WireFixtures.shared.notCompleted[0].backgroundReply,
        .http(statusCode: 200, body: Data("not a protocol reply".utf8)),
        .noResponse,
    ])
    func receiverRefusalStaysKeptButInvalidRepliesCanRearm(reply: BackgroundDeliveryReply) async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let file = try #require(fixture.session.uploads.first?.file)
        fixture.session.active = []

        try fixture.queue.receive(record: try #require(fixture.session.uploads.first?.record), reply: reply)

        #expect(fixture.session.uploads.count == 1)
        #expect(try Data(contentsOf: file) == Data("abc".utf8))
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
        #expect(try fixture.files.outbox.queuedCaptures().count == 1)
        if case .http(let status, _) = reply, status == 409 {
            #expect(fixture.events.values == [.queued(fixedCapture.id), .kept(fixedCapture.id, code: .conflict)])
        } else {
            #expect(fixture.events.values == [.queued(fixedCapture.id), .failed(fixedCapture.id, category: .queueRecovery)])
        }
        let session = FakeBackgroundSession()
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session)
        try await relaunched.rearm()
        if case .http(let status, _) = reply, status == 409 {
            #expect(session.uploads.isEmpty)
            try await relaunched.migratePending()
            #expect(session.uploads.isEmpty)
        } else {
            #expect(session.uploads.count == 1)
        }
    }

    @Test func aCompletionThatCannotBeRecordedKeepsTheWaitingCopy() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let copy = try #require(fixture.session.uploads.first?.file)
        let recordPath = fixture.files.directory.appendingPathComponent(fixedCapture.id.uuidString + ".delivered.json")
        try FileManager.default.createDirectory(at: recordPath, withIntermediateDirectories: false)
        let reply = WireFixtures.shared.completed.backgroundReply

        #expect(throws: CaptureOutbox.OutboxError.alreadyRecorded) {
            try fixture.queue.receive(record: try #require(fixture.session.uploads.first?.record), reply: reply)
        }

        #expect(try Data(contentsOf: copy) == Data("abc".utf8))
        #expect(try fixture.files.outbox.queuedCaptures().count == 1)
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test func queuedMarkerIsEmptyAndTheTaskStemReconstructsItsMetadata() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let record = try #require(fixture.session.uploads.first?.record)

        #expect(QueuedCapture(stem: record.stem) == record)
        #expect(try Data(contentsOf: fixture.files.directory.appendingPathComponent(record.stem + ".queued")).isEmpty)
    }

    @Test func aReplyNeedsNoDirectoryListing() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let record = try #require(fixture.session.uploads.first?.record)
        #expect(chmod(fixture.files.directory.path, 0o300) == 0)
        defer { chmod(fixture.files.directory.path, 0o700) }

        try fixture.queue.receive(record: record, reply: WireFixtures.shared.completed.backgroundReply)

        #expect(fixture.files.outbox.hasDeliveredRecord(for: fixedCapture.id))
        #expect(!fixture.files.outbox.hasWaitingCopy(for: record))
        #expect(fixture.events.values == [.queued(fixedCapture.id), .completed(fixedCapture.id), .waitingCopyDeleted(fixedCapture.id)])
    }

    @Test func successNoHeldSourceOrNoConfigurationDoesNotQueueAnything() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        #expect(try !fixture.queue.handoff(fixedCapture, source: fixture.source, after: .completed))
        #expect(try !fixture.queue.handoff(fixedCapture, source: nil, after: .failed(.audioUnreadable)))
        #expect(try !fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.notConfigured)))
        let unconfigured = QueuedDelivery(outbox: fixture.files.outbox, endpoint: nil, session: fixture.session)
        #expect(try !unconfigured.handoff(fixedCapture, source: fixture.source, after: .failed(.transport)))
        #expect(fixture.session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(!fixture.source.isClosed)
        #expect(try fixture.files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    @Test func expiryAfterDeliveryDoesNotHandOff() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.files.outbox.markDelivered(fixedCapture, note: fixedCapture.noteName)

        #expect(try !fixture.queue.handoff(fixedCapture, source: fixture.source, after: .backgroundTimeExpired))

        #expect(fixture.session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
    }

    @Test func replyAfterManualDeliveryCleansTheCopyWithoutReuploading() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let file = try #require(fixture.session.uploads.first?.file)
        try fixture.files.outbox.markDelivered(fixedCapture, note: fixedCapture.noteName)

        try fixture.queue.receive(record: try #require(fixture.session.uploads.first?.record), reply: .transportFailure)

        #expect(fixture.session.uploads.count == 1)
        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(fixture.events.values == [.queued(fixedCapture.id), .waitingCopyDeleted(fixedCapture.id)])
    }

    @Test func handoffDuringTaskListingDoesNotDuplicateTheUpload() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        fixture.session.listing = {
            do { try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .backgroundTimeExpired) }
            catch { Issue.record(error) }
        }

        try await fixture.queue.rearm()

        #expect(fixture.session.uploads.map(\.captureID) == [fixedCapture.id])
    }

    @Test func rearmDoesNotUploadAMissingWaitingCopy() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        try FileManager.default.removeItem(at: try #require(fixture.session.uploads.first?.file))
        let session = FakeBackgroundSession()
        let queue = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session)

        try await queue.rearm()

        #expect(session.uploads.isEmpty)
        #expect(try fixture.files.outbox.queuedCaptures().count == 1)
    }

    @Test func rearmKeepsExistingSystemTasksAndCleansCopiesAlreadyDeliveredByManualSend() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let file = try #require(fixture.session.uploads.first?.file)
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: fixture.session)
        try await relaunched.rearm()
        #expect(fixture.session.uploads.count == 1)

        try fixture.files.outbox.markDelivered(fixedCapture, note: fixedCapture.noteName)
        try await relaunched.rearm()

        #expect(!FileManager.default.fileExists(atPath: file.path))
        #expect(try fixture.files.outbox.queuedCaptures().isEmpty)
        #expect(fixture.session.uploads.count == 1)
        #expect(fixture.events.values == [.queued(fixedCapture.id)])
    }

    @Test func twoCapturesCanWaitTogetherWithoutDuplicatingAHandoff() throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        let second = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt.addingTimeInterval(40))
        try fixture.files.recorderWrote(second.id, bytes: "second")
        try fixture.files.outbox.markFinalized(second)
        let source = try #require(HeldReadSource(path: fixture.files.outbox.audioURL(for: second.id).path))
        defer { source.close() }

        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .backgroundTimeExpired)
        try fixture.queue.handoff(second, source: source, after: .failed(.sendInFlight))
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))

        #expect(fixture.session.uploads.map(\.captureID) == [fixedCapture.id, second.id])
        #expect(try fixture.files.outbox.queuedCaptures().count == 2)
        #expect(try fixture.session.uploads.map { try Data(contentsOf: $0.file) } == [Data("abc".utf8), Data("second".utf8)])
    }

    @Test func queueMetadataSurvivesRelaunchAndMissingTasksAreRearmedWithoutTheRecording() async throws {
        let fixture = try QueueFixture(); defer { fixture.files.clean(); fixture.source.close() }
        try fixture.queue.handoff(fixedCapture, source: fixture.source, after: .failed(.transport))
        let upload = try #require(fixture.session.uploads.first)
        // Closed protected records cannot be opened while locked. Recovery
        // must use their directory entries, not the JSON contents.
        for name in try FileManager.default.contentsOfDirectory(atPath: fixture.files.directory.path) where name.hasSuffix(".queued") {
            try Data("unreadable record body".utf8).write(to: fixture.files.directory.appendingPathComponent(name))
        }
        try FileManager.default.removeItem(at: fixture.files.outbox.audioURL(for: fixedCapture.id))
        try FileManager.default.removeItem(at: fixture.files.directory.appendingPathComponent(fixedCapture.id.uuidString + ".ready.json"))
        let relaunchedSession = FakeBackgroundSession()
        let relaunched = QueuedDelivery(outbox: fixture.files.outbox, endpoint: URL(string: "https://receiver.example")!, session: relaunchedSession)

        try await relaunched.rearm()
        try await relaunched.rearm()

        #expect(relaunchedSession.uploads.count == 1)
        let rearmed = try #require(relaunchedSession.uploads.first)
        #expect(rearmed.file == upload.file)
        #expect(rearmed.request.value(forHTTPHeaderField: "Quicknote-Content-SHA256") == upload.request.value(forHTTPHeaderField: "Quicknote-Content-SHA256"))
        #expect(rearmed.request.value(forHTTPHeaderField: "Quicknote-Capture-Time") == "2026-10-16T09:41:07Z")
    }
}

@MainActor
private struct QueueFixture {
    let files: OutboxFiles
    let source: HeldReadSource
    let session: FakeBackgroundSession
    let queue: QueuedDelivery
    let events: HandoffEvents

    init() throws {
        files = try OutboxFiles()
        try files.recorderWrote(fixedCapture.id)
        try files.outbox.markFinalized(fixedCapture)
        source = try #require(HeldReadSource(path: files.outbox.audioURL(for: fixedCapture.id).path))
        session = FakeBackgroundSession()
        let events = HandoffEvents()
        self.events = events
        queue = QueuedDelivery(outbox: files.outbox, endpoint: URL(string: "https://receiver.example")!, session: session,
                               event: { events.values.append($0) })
    }
}

@MainActor
private final class HandoffEvents {
    var values: [HandoffEvent] = []
}
