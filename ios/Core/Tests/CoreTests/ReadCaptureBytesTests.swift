@testable import Core
import Darwin
import Foundation
import Testing

@Suite struct ReadCaptureBytesTests {
    @Test(arguments: [0, DeliveryProtocol.maxBodyBytes + 1])
    func emptyAndOversizedFilesAreRejected(size: Int) throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let url = try files.recorderWrote(fixedCapture.id, bytes: "")
        let writer = try FileHandle(forWritingTo: url)
        try writer.truncate(atOffset: UInt64(size))
        try writer.close()
        let source = try #require(HeldReadSource(path: url.path))
        defer { source.close() }

        #expect(throws: CaptureOutbox.OutboxError.tooLarge) { try source.readAll() }
        #expect(throws: CaptureOutbox.OutboxError.tooLarge) { try files.outbox.audio(for: fixedCapture) }
    }

    @Test func nonRegularFilesAreRejected() throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let source = try #require(HeldReadSource(path: files.directory.path))
        defer { source.close() }

        #expect(throws: CaptureOutbox.OutboxError.audioMissing) { try source.readAll() }
    }

    @Test func aShortReadCannotDeliverPartialBytes() throws {
        let files = try OutboxFiles(); defer { files.clean() }
        let url = try files.recorderWrote(fixedCapture.id)
        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC)
        #expect(descriptor >= 0)
        defer { close(descriptor) }

        #expect(throws: CaptureOutbox.OutboxError.unavailable(EIO)) {
            try readCaptureBytes(descriptor: descriptor, read: { _, _, _ in 2 })
        }
    }
}
