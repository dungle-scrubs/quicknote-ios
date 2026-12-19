import Darwin
import Foundation

/// Durable, app-owned storage for new captures awaiting delivery.
///
/// The recorder creates and holds `<UUID>.m4a` itself. A capture becomes
/// sendable only when `markFinalized` creates its ready record after a clean
/// native stop; a file without one (failed preparation, interruption) is
/// retained but never listed. Records are created as new files and never
/// rewritten, so finalizing while the phone is locked never reopens a closed
/// protected file. The only deletion is `discard`, for a note the no-speech
/// rule ended, and it refuses once a ready record exists, so a capture that
/// became sendable is never deleted.
public struct CaptureOutbox: Sendable {
    public enum OutboxError: Error, Equatable, Sendable {
        case audioMissing
        case alreadyRecorded
        case tooLarge
        case unavailable(Int32)
    }

    public let directory: URL

    public init(directory: URL) {
        self.directory = directory
    }

    public func audioURL(for id: UUID) -> URL {
        directory.appendingPathComponent(id.uuidString + ".m4a", isDirectory: false)
    }

    /// Records that the recorder finished writing this capture's file. Called
    /// only after a clean native stop; the file must exist. The record carries
    /// this build's version, the durable marker that makes the capture
    /// auto-eligible; version 1 records predate automatic sending.
    public func markFinalized(_ capture: CaptureIdentity) throws {
        var info = stat()
        guard lstat(audioURL(for: capture.id).path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else {
            throw OutboxError.audioMissing
        }
        try createRecord(
            ReadyRecord(version: Self.readyRecordVersion, id: capture.id, capturedAt: Int64(capture.capturedAt.timeIntervalSince1970)),
            named: capture.id.uuidString + Self.readySuffix
        )
    }

    /// Deletes an unfinalized capture's audio file: a note the no-speech
    /// rule ended holds no words worth keeping. Refuses while anything sits
    /// at the capture's ready-record path, so a finalized capture is never
    /// deleted. Unlink removes the named entry itself and never follows a
    /// symlink, and a file that is already missing is not an error.
    public func discard(_ capture: CaptureIdentity) throws {
        guard !hasReadyRecord(for: capture.id) else { throw OutboxError.alreadyRecorded }
        guard unlink(audioURL(for: capture.id).path) == 0 || errno == ENOENT else {
            throw OutboxError.unavailable(errno)
        }
    }

    /// Reads a capture's bytes for a deliberate Send. Requires protected data.
    public func audio(for capture: CaptureIdentity) throws -> Data {
        let fd = open(audioURL(for: capture.id).path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard fd >= 0 else { throw OutboxError.unavailable(errno) }
        defer { close(fd) }
        return try readCaptureBytes(descriptor: fd)
    }

    /// Records the receiver's verified completion. The audio file is kept.
    public func markDelivered(_ capture: CaptureIdentity, note: String) throws {
        try createRecord(
            DeliveredRecord(version: 1, id: capture.id, note: note),
            named: capture.id.uuidString + Self.deliveredSuffix
        )
    }

    /// Presence is enough for queue recovery while locked: delivered records
    /// are immutable, exclusively created after a verified completion.
    public func hasDeliveredRecord(for id: UUID) -> Bool {
        var info = stat()
        let path = directory.appendingPathComponent(id.uuidString + Self.deliveredSuffix).path
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    /// Anything at the ready record's path, whatever its type, counts as a
    /// ready record: record reads follow what sits there, so presence alone
    /// keeps the capture from being deleted. The app itself never writes
    /// anything but a regular file there.
    func hasReadyRecord(for id: UUID) -> Bool {
        var info = stat()
        return lstat(directory.appendingPathComponent(id.uuidString + Self.readySuffix).path, &info) == 0
    }

    /// Ready captures, newest first. Reading records requires protected data.
    /// Ready records of every known version are listed, so captures made
    /// before automatic sending keep their manual Send.
    public func entries() throws -> [OutboxEntry] {
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        return names.compactMap { name -> OutboxEntry? in
            guard name.hasSuffix(Self.readySuffix),
                  let id = UUID(uuidString: String(name.dropLast(Self.readySuffix.count))),
                  let ready: ReadyRecord = readRecord(named: name),
                  (1...Self.readyRecordVersion).contains(ready.version), ready.id == id else { return nil }
            let capture = CaptureIdentity(id: id, capturedAt: Date(timeIntervalSince1970: TimeInterval(ready.capturedAt)))
            if let delivered: DeliveredRecord = readRecord(named: id.uuidString + Self.deliveredSuffix),
               delivered.version == 1, delivered.id == id {
                return OutboxEntry(capture: capture, state: .delivered(note: delivered.note))
            }
            return OutboxEntry(capture: capture, state: .pending)
        }
        .sorted { $0.capture.capturedAt > $1.capture.capturedAt }
    }

    static let readySuffix = ".ready.json"
    static let deliveredSuffix = ".delivered.json"
    static let queuedSuffix = ".queued"
    static let keptSuffix = ".kept"
    static let waitingSuffix = ".waiting.m4a"
    /// The ready-record version this build writes; 2 marks the capture as
    /// auto-eligible. Version 1 is the last pre-automatic-sending version.
    static let readyRecordVersion = 2

    private struct DeliveredRecord: Codable {
        let version: Int
        let id: UUID
        let note: String
    }

    private struct ReadyRecord: Codable {
        let version: Int
        let id: UUID
        let capturedAt: Int64
    }

    private func readRecord<Record: Decodable>(named name: String) -> Record? {
        let url = directory.appendingPathComponent(name, isDirectory: false)
        guard let data = try? Data(contentsOf: url), data.count < 4096 else { return nil }
        return try? JSONDecoder().decode(Record.self, from: data)
    }

    /// Creates `name` with `record`, failing if it exists. The record appears
    /// complete or not at all: it is written to a private temporary name and
    /// renamed exclusively, so no existing file is ever rewritten.
    private func createRecord<Record: Encodable>(_ record: Record, named name: String) throws {
        try createRecord(data: JSONEncoder().encode(record), named: name)
    }

    private func createRecord(data: Data, named name: String) throws {
        let final = directory.appendingPathComponent(name, isDirectory: false).path
        let temporary = directory.appendingPathComponent(".\(name).\(UUID().uuidString).tmp", isDirectory: false).path
        let fd = open(temporary, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard fd >= 0 else { throw OutboxError.unavailable(errno) }
        let written = data.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
        let synced = fsync(fd) == 0
        close(fd)
        guard written == data.count, synced else {
            let failure = errno
            unlink(temporary)
            throw OutboxError.unavailable(failure)
        }
        guard renamex_np(temporary, final, UInt32(RENAME_EXCL)) == 0 else {
            let failure = errno
            unlink(temporary)
            throw failure == EEXIST ? OutboxError.alreadyRecorded : OutboxError.unavailable(failure)
        }
    }
}

extension CaptureOutbox {
    public func waitingURL(for record: QueuedCapture) -> URL {
        directory.appendingPathComponent(record.stem + Self.waitingSuffix, isDirectory: false)
    }

    public func hasWaitingCopy(for record: QueuedCapture) -> Bool {
        var info = stat()
        return lstat(waitingURL(for: record).path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    func hasQueuedRecord(for record: QueuedCapture) -> Bool {
        var info = stat()
        let path = directory.appendingPathComponent(record.recordName).path
        return lstat(path, &info) == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    struct MigrationScan: Sendable {
        let captures: [CaptureIdentity]
        let unqueued: Int
        let alreadyQueued: Int
        let delivered: Int
    }

    func migrationScan(enqueued: Set<UUID>, skipping: UUID?) throws -> MigrationScan {
        guard FileManager.default.fileExists(atPath: directory.path) else {
            return MigrationScan(captures: [], unqueued: 0, alreadyQueued: 0, delivered: 0)
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: directory.path)
        let delivered = Set(names.compactMap { name -> UUID? in
            guard name.hasSuffix(Self.deliveredSuffix) else { return nil }
            return UUID(uuidString: String(name.dropLast(Self.deliveredSuffix.count)))
        })
        let copied = Set(names.compactMap(QueuedCapture.init(recordName:)).filter {
            $0.state == .kept || hasWaitingCopy(for: $0)
        }.map { $0.capture.id }).union(enqueued)
        var unqueued = 0
        var alreadyQueued = 0
        var deliveredCount = 0
        let captures = names.compactMap { name -> CaptureIdentity? in
            guard name.hasSuffix(Self.readySuffix),
                  let id = UUID(uuidString: String(name.dropLast(Self.readySuffix.count))) else { return nil }
            if delivered.contains(id), hasDeliveredRecord(for: id) { deliveredCount += 1; return nil }
            if copied.contains(id) { alreadyQueued += 1; return nil }
            unqueued += 1
            guard id != skipping, let ready: ReadyRecord = readRecord(named: name),
                  (1...Self.readyRecordVersion).contains(ready.version), ready.id == id else { return nil }
            return CaptureIdentity(id: id, capturedAt: Date(timeIntervalSince1970: TimeInterval(ready.capturedAt)))
        }.sorted { $0.capturedAt > $1.capturedAt }
        return MigrationScan(captures: captures, unqueued: unqueued, alreadyQueued: alreadyQueued, delivered: deliveredCount)
    }

    public func queuedCaptures() throws -> [QueuedCapture] {
        try FileManager.default.contentsOfDirectory(atPath: directory.path).compactMap(QueuedCapture.init(recordName:))
    }

    func stageWaitingCopy(_ capture: CaptureIdentity, body: Data) throws -> QueuedCapture {
        let record = QueuedCapture(capture: capture, digest: DeliveryProtocol.sha256Hex(body))
        let kept = QueuedCapture(capture: capture, digest: record.digest, state: .kept)
        if hasQueuedRecord(for: kept) { return kept }
        // Publish the metadata first. A crash before the atomic copy leaves
        // no uploadable copy; a crash after it is recovered by re-arm.
        do { try createRecord(data: Data(), named: record.recordName) }
        catch OutboxError.alreadyRecorded { }
        if hasQueuedRecord(for: kept) {
            try FileManager.default.removeItem(at: directory.appendingPathComponent(record.recordName))
            return kept
        }
        let copy = waitingURL(for: record)
        if !FileManager.default.fileExists(atPath: copy.path) {
            var options: Data.WritingOptions = [.atomic]
            #if os(iOS)
            options.insert(.completeFileProtectionUntilFirstUserAuthentication)
            #endif
            try body.write(to: copy, options: options)
        }
        return record
    }

    /// Marks bytes the receiver refused on the first attempt. There is no
    /// waiting copy to keep; the marker alone stops the migration.
    func markKept(_ capture: CaptureIdentity, body: Data) throws {
        let kept = QueuedCapture(capture: capture, digest: DeliveryProtocol.sha256Hex(body), state: .kept)
        do { try createRecord(data: Data(), named: kept.recordName) }
        catch OutboxError.alreadyRecorded { }
    }

    func keep(_ record: QueuedCapture) throws {
        let kept = QueuedCapture(capture: record.capture, digest: record.digest, state: .kept)
        let source = directory.appendingPathComponent(record.recordName).path
        let destination = directory.appendingPathComponent(kept.recordName).path
        guard renamex_np(source, destination, UInt32(RENAME_EXCL)) == 0 else {
            throw OutboxError.unavailable(errno)
        }
    }

    func deleteWaitingCopy(_ record: QueuedCapture) throws {
        let copy = waitingURL(for: record)
        if FileManager.default.fileExists(atPath: copy.path) {
            try FileManager.default.removeItem(at: copy)
        }
        try FileManager.default.removeItem(at: directory.appendingPathComponent(record.recordName))
    }
}

public struct OutboxEntry: Equatable, Sendable {
    public enum State: Equatable, Sendable {
        case pending
        case delivered(note: String)
    }

    public let capture: CaptureIdentity
    public let state: State

    public init(capture: CaptureIdentity, state: State) {
        self.capture = capture
        self.state = state
    }
}
