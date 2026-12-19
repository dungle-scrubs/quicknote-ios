import Core
import Foundation
import Testing

/// An isolated outbox directory. Its "audio" files hold invented non-audio bytes.
struct OutboxFiles {
    let directory: URL

    init() throws {
        directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("outbox-tests-" + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    }

    var outbox: CaptureOutbox { CaptureOutbox(directory: directory) }

    /// Stands in for the file AVAudioRecorder creates and closes.
    @discardableResult
    func recorderWrote(_ id: UUID, bytes: String = "abc") throws -> URL {
        let url = outbox.audioURL(for: id)
        try Data(bytes.utf8).write(to: url, options: .withoutOverwriting)
        return url
    }

    func markLegacyFinalized(_ capture: CaptureIdentity) throws {
        struct ReadyRecord: Encodable {
            let version = 1
            let id: UUID
            let capturedAt: Int64
        }
        let record = ReadyRecord(id: capture.id, capturedAt: Int64(capture.capturedAt.timeIntervalSince1970))
        try JSONEncoder().encode(record).write(to: directory.appendingPathComponent(capture.id.uuidString + ".ready.json"))
    }

    func clean() { try? FileManager.default.removeItem(at: directory) }
}

let fixedCapture = CaptureIdentity(
    id: UUID(uuidString: "3F2C8A1E-6B7D-4C9A-9E21-5D4B7A8C0F13")!,
    capturedAt: Date(timeIntervalSince1970: 1_792_143_667)
)

@Suite struct CaptureOutboxTests {
    @Test func finalizedCaptureStaysPendingAcrossRelaunchAndUnrecordedFilesAreIgnored() throws {
        let files = try OutboxFiles(); defer { files.clean() }
        try files.recorderWrote(fixedCapture.id)
        try files.recorderWrote(UUID())  // failed or interrupted: no ready record
        try files.outbox.markFinalized(fixedCapture)

        let relaunched = CaptureOutbox(directory: files.directory)

        #expect(try relaunched.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    /// The ready record this build writes carries version 2, the durable
    /// marker of auto-eligibility, while version 1 records written before
    /// automatic sending stay listed with their manual Send.
    @Test func thisBuildWritesAutoEligibleReadyRecordsAndLegacyOnesStayListed() throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let legacy = CaptureIdentity(id: UUID(), capturedAt: Date(timeIntervalSince1970: 1_792_143_000))
        try files.recorderWrote(legacy.id)
        try files.markLegacyFinalized(legacy)
        try files.recorderWrote(fixedCapture.id)

        try files.outbox.markFinalized(fixedCapture)

        struct ReadyFile: Decodable { let version: Int }
        let fresh = try JSONDecoder().decode(ReadyFile.self, from: Data(contentsOf: files.directory.appendingPathComponent(fixedCapture.id.uuidString + ".ready.json")))
        #expect(fresh.version == 2)
        #expect(try files.outbox.entries().map(\.capture) == [fixedCapture, legacy])
    }

    @Test func deliveredCaptureShowsItsNoteAcrossRelaunchAndKeepsItsAudio() throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let audio = try files.recorderWrote(fixedCapture.id)
        try files.outbox.markFinalized(fixedCapture)

        try files.outbox.markDelivered(fixedCapture, note: "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13.md")

        let relaunched = CaptureOutbox(directory: files.directory)
        #expect(try relaunched.entries() == [
            OutboxEntry(capture: fixedCapture, state: .delivered(note: "3f2c8a1e-6b7d-4c9a-9e21-5d4b7a8c0f13.md")),
        ])
        #expect(try Data(contentsOf: audio) == Data("abc".utf8))
    }

    /// A discard deletes an unfinalized capture's file and nothing else, and
    /// refuses - deleting nothing - once the capture has a ready record, so a
    /// finalized capture can never be deleted.
    @Test func discardDeletesAnUnfinalizedCaptureButRefusesAFinalizedOne() throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let unfinalized = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt)
        let audio = try files.recorderWrote(unfinalized.id)

        try files.outbox.discard(unfinalized)

        #expect(!FileManager.default.fileExists(atPath: audio.path))
        #expect(try files.outbox.entries() == [])

        try files.recorderWrote(fixedCapture.id)
        try files.outbox.markFinalized(fixedCapture)
        #expect(throws: CaptureOutbox.OutboxError.alreadyRecorded) {
            try files.outbox.discard(fixedCapture)
        }
        #expect(FileManager.default.fileExists(atPath: files.outbox.audioURL(for: fixedCapture.id).path))
        #expect(try files.outbox.entries() == [OutboxEntry(capture: fixedCapture, state: .pending)])
    }

    /// Anything at the ready record's path, whatever its type, makes the
    /// discard refuse and keeps the audio file in place: record reads follow
    /// what sits there, so the capture may be reachable, and the app never
    /// writes anything but a regular file there.
    @Test func discardRefusesAnythingAtTheReadyRecordPathAndKeepsTheAudio() throws {
        let files = try OutboxFiles(); defer { files.clean() }

        // A symlink at the ready path, pointing at another capture's record.
        try files.recorderWrote(fixedCapture.id)
        try files.markLegacyFinalized(fixedCapture)
        let linked = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt)
        let linkedAudio = try files.recorderWrote(linked.id)
        try FileManager.default.createSymbolicLink(
            at: files.directory.appendingPathComponent(linked.id.uuidString + ".ready.json"),
            withDestinationURL: files.directory.appendingPathComponent(fixedCapture.id.uuidString + ".ready.json")
        )

        #expect(throws: CaptureOutbox.OutboxError.alreadyRecorded) {
            try files.outbox.discard(linked)
        }
        #expect(FileManager.default.fileExists(atPath: linkedAudio.path))

        // A directory at the ready path occupies the name the same way.
        let occupied = CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt)
        let occupiedAudio = try files.recorderWrote(occupied.id)
        try FileManager.default.createDirectory(
            at: files.directory.appendingPathComponent(occupied.id.uuidString + ".ready.json"),
            withIntermediateDirectories: false
        )

        #expect(throws: CaptureOutbox.OutboxError.alreadyRecorded) {
            try files.outbox.discard(occupied)
        }
        #expect(FileManager.default.fileExists(atPath: occupiedAudio.path))
    }

    /// A capture whose file never made it to disk is fully discarded: a
    /// missing file is not an error.
    @Test func discardingAMissingFileIsNotAnError() throws {
        let files = try OutboxFiles(); defer { files.clean() }

        try files.outbox.discard(CaptureIdentity(id: UUID(), capturedAt: fixedCapture.capturedAt))

        #expect(try files.outbox.entries() == [])
    }
}
