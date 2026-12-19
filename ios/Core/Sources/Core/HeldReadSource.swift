import Darwin
import Foundation

/// A read descriptor held on the open recording from recording time. Reads
/// through it stay possible after the recorder closes the file, including
/// while the phone is locked, because the descriptor was opened before the
/// close; reopening a closed file under a stricter class does not. The
/// consumer closes the descriptor when its send settles.
public final class HeldReadSource: @unchecked Sendable {
    private let fd: Int32
    private let lock = NSLock()
    private var closed = false

    /// Opens one read descriptor on the open recording. Nil when it cannot
    /// be opened, for example while the device is locked: the capture still
    /// records and stays pending for a later by-path send after unlock.
    public init?(path: String) {
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        self.fd = descriptor
    }

    deinit { close() }

    /// Whether the descriptor has been closed. Inspectable so the holder's
    /// lifecycle is observable.
    public var isClosed: Bool {
        lock.lock(); defer { lock.unlock() }
        return closed
    }

    /// Reads the capture's whole content through the held descriptor, from
    /// the start. Mirrors `CaptureOutbox.audio(for:)`: the size comes from
    /// `fstat`, with the same nonempty size limit the receiver enforces.
    public func readAll() throws -> Data {
        try lock.withLock {
            guard !closed else { throw CaptureOutbox.OutboxError.unavailable(EBADF) }
            return try readCaptureBytes(descriptor: fd)
        }
    }

    /// Closes the descriptor. Idempotent; the descriptor also closes on
    /// dealloc, so a source is never leaked.
    public func close() {
        lock.lock(); defer { lock.unlock() }
        guard !closed else { return }
        closed = true
        Darwin.close(fd)
    }
}

/// Receives each capture at the boundary where it became sendable: after the
/// recorder confirmed the stop and the ready record was written. The read
/// descriptor held since recording travels with it, nil when none could be
/// opened. Called before the stop returns, so implementations must not block
/// on the send itself; the send runs in its own task.
public protocol CaptureDeliverer: Sendable {
    func captureFinalized(_ capture: CaptureIdentity, readSource: HeldReadSource?) async -> Void
}
