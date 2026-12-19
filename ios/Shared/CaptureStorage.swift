import Core
import Foundation

enum CaptureStorage {
    /// New captures only: app-owned Application Support, which the system does
    /// not purge, excluded from backup. New recordings and the records beside
    /// them inherit the directory's `completeUntilFirstUserAuthentication`
    /// class; existing files keep theirs. Recordings in the old temporary
    /// QuicknoteProbe directory are never listed, read or moved here.
    /// Computing the URL performs no file access.
    static let outbox = CaptureOutbox(
        directory: URL.applicationSupportDirectory.appendingPathComponent("QuicknoteOutbox", isDirectory: true)
    )
}
