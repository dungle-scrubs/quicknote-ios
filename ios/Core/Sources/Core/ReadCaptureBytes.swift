import Darwin
import Foundation

/// One bounded read at offset zero for both the held and by-path sources.
func readCaptureBytes(descriptor: Int32, read: (Int32, UnsafeMutableRawPointer?, Int) -> Int = { pread($0, $1, $2, 0) }) throws -> Data {
    var info = stat()
    guard fstat(descriptor, &info) == 0 else { throw CaptureOutbox.OutboxError.unavailable(errno) }
    guard info.st_mode & S_IFMT == S_IFREG else { throw CaptureOutbox.OutboxError.audioMissing }
    guard info.st_size > 0, info.st_size <= DeliveryProtocol.maxBodyBytes else { throw CaptureOutbox.OutboxError.tooLarge }
    var data = Data(count: Int(info.st_size))
    let count = data.withUnsafeMutableBytes { read(descriptor, $0.baseAddress, $0.count) }
    guard count >= 0 else { throw CaptureOutbox.OutboxError.unavailable(errno) }
    guard count == data.count else { throw CaptureOutbox.OutboxError.unavailable(EIO) }
    return data
}
