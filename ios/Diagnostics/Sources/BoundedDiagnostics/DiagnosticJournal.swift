import Darwin
import Foundation

public struct DiagnosticJournal: Sendable {
    public let url: URL
    public let configuration: JournalConfiguration

    public init(url: URL, configuration: JournalConfiguration) {
        self.url = url
        self.configuration = configuration
    }

    @discardableResult
    public func append(_ event: DiagnosticEvent) -> JournalAppendResult {
        guard configuration.accepts(event), let encoded = try? JSONEncoder().encode(event),
              encoded.count + 1 <= configuration.maximumLineBytes else { return .invalidEvent }
        guard case .success(let parent) = openParent() else { return .unavailable }
        defer { Darwin.close(parent) }
        let flags = O_RDWR | O_APPEND | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_EXLOCK
        var descriptor = openat(parent, url.lastPathComponent, flags)
        var created = false
        if descriptor < 0 && errno == ENOENT {
            descriptor = openat(parent, url.lastPathComponent, flags | O_CREAT | O_EXCL, S_IRUSR | S_IWUSR)
            created = descriptor >= 0
            if descriptor < 0 && errno == EEXIST {
                descriptor = openat(parent, url.lastPathComponent, flags)
            }
        }
        guard descriptor >= 0 else { return errno == EWOULDBLOCK ? .busy : .unavailable }
        defer { Darwin.close(descriptor) }
        defer { flock(descriptor, LOCK_UN) }
        guard privateFileRejection(descriptor) == nil else { return .unavailable }
        if created {
            guard applyProtectionToNewFile(descriptor), writeOnce(configuration.header, descriptor: descriptor) else {
                return .unavailable
            }
        }
        guard case .events(let events) = readLocked(descriptor) else { return .invalidJournal }
        guard events.count < configuration.maximumEvents else { return .capacityReached }
        var line = encoded
        line.append(0x0A)
        return writeOnce(line, descriptor: descriptor) ? .appended : .invalidJournal
    }

    public func read() -> JournalReadResult {
        let parent: Int32
        switch openParent() {
        case .success(let descriptor): parent = descriptor
        case .failure(let reason): return .unavailable(reason)
        }
        defer { Darwin.close(parent) }
        let descriptor = openat(parent, url.lastPathComponent, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK | O_SHLOCK)
        guard descriptor >= 0 else {
            let code = errno
            return code == ENOENT ? .absent : .unavailable(.fileOpenFailed(errno: code))
        }
        defer { Darwin.close(descriptor) }
        defer { flock(descriptor, LOCK_UN) }
        if let reason = privateFileRejection(descriptor) { return .unavailable(reason) }
        return readLocked(descriptor)
    }

    private func openParent() -> Result<Int32, JournalReadFailure> {
        guard url.isFileURL, !url.hasDirectoryPath, url.path == url.standardizedFileURL.path,
              !url.lastPathComponent.isEmpty else { return .failure(.parentLocationRejected) }
        let descriptor = Darwin.open(url.deletingLastPathComponent().path,
                                     O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC | O_NONBLOCK)
        guard descriptor >= 0 else { return .failure(.parentOpenFailed(errno: errno)) }
        var info = stat()
        let reason: JournalReadFailure
        if fstat(descriptor, &info) != 0 {
            reason = .parentStatFailed(errno: errno)
        } else if info.st_mode & S_IFMT != S_IFDIR {
            reason = .parentTypeRejected
        } else if info.st_uid != getuid() {
            reason = .parentOwnerRejected
        } else if info.st_mode & 0o022 != 0 {
            reason = .parentModeRejected(mode: UInt16(info.st_mode & 0o777))
        } else {
            return .success(descriptor)
        }
        Darwin.close(descriptor)
        return .failure(reason)
    }

    private func privateFileRejection(_ descriptor: Int32) -> JournalReadFailure? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return .fileStatFailed(errno: errno) }
        guard info.st_mode & S_IFMT == S_IFREG else { return .fileTypeRejected }
        guard info.st_nlink == 1 else { return .fileLinkCountRejected(links: UInt64(info.st_nlink)) }
        guard info.st_uid == getuid() else { return .fileOwnerRejected }
        guard info.st_mode & 0o077 == 0 else { return .fileModeRejected(mode: UInt16(info.st_mode & 0o777)) }
        return nil
    }

    private func applyProtectionToNewFile(_ descriptor: Int32) -> Bool {
        #if os(iOS)
        let protection: FileProtectionType = switch configuration.protection {
        case .afterFirstUnlock: .completeUntilFirstUserAuthentication
        case .complete: .complete
        case .completeUnlessOpen: .completeUnlessOpen
        }
        var opened = stat()
        var named = stat()
        guard fstat(descriptor, &opened) == 0, lstat(url.path, &named) == 0,
              opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { return false }
        do {
            try FileManager.default.setAttributes([.protectionKey: protection], ofItemAtPath: url.path)
            guard try FileManager.default.attributesOfItem(atPath: url.path)[.protectionKey] as? FileProtectionType == protection,
                  lstat(url.path, &named) == 0, opened.st_dev == named.st_dev, opened.st_ino == named.st_ino else { return false }
        } catch { return false }
        #endif
        return privateFileRejection(descriptor) == nil
    }

    private func writeOnce(_ bytes: Data, descriptor: Int32) -> Bool {
        bytes.withUnsafeBytes { buffer in
            Darwin.write(descriptor, buffer.baseAddress, buffer.count) == buffer.count
        }
    }

    private func readLocked(_ descriptor: Int32) -> JournalReadResult {
        var info = stat()
        guard fstat(descriptor, &info) == 0, info.st_size >= configuration.header.count,
              info.st_size <= configuration.maximumBytes else { return .invalid }
        var bytes = [UInt8](repeating: 0, count: Int(info.st_size))
        let readResult: Result<Int, JournalReadFailure> = bytes.withUnsafeMutableBytes { buffer in
            let count = pread(descriptor, buffer.baseAddress, buffer.count, 0)
            return count >= 0 ? .success(count) : .failure(.contentReadFailed(errno: errno))
        }
        let count: Int
        switch readResult {
        case .success(let value): count = value
        case .failure(let reason): return .unavailable(reason)
        }
        guard count == bytes.count else {
            return .unavailable(.contentReadShort(expected: bytes.count, actual: count))
        }
        return Self.decode(Data(bytes), configuration: configuration)
    }

    public static func decode(_ data: Data, configuration: JournalConfiguration) -> JournalReadResult {
        guard data.count <= configuration.maximumBytes, data.starts(with: configuration.header),
              data.last == 0x0A else { return .invalid }
        let payload = data.dropFirst(configuration.header.count)
        if payload.isEmpty { return .events([]) }
        let lines = payload.dropLast().split(separator: 0x0A, omittingEmptySubsequences: false)
        guard lines.count <= configuration.maximumEvents else { return .invalid }
        var events: [DiagnosticEvent] = []
        for line in lines {
            guard !line.isEmpty, line.count + 1 <= configuration.maximumLineBytes,
                  hasOnlySchemaFields(Data(line)),
                  let event = try? JSONDecoder().decode(DiagnosticEvent.self, from: Data(line)),
                  configuration.accepts(event) else { return .invalid }
            events.append(event)
        }
        return .events(events)
    }

    private static func hasOnlySchemaFields(_ data: Data) -> Bool {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              Set(object.keys).isSubset(of: ["component", "operation", "stage", "monotonicNanoseconds", "flag", "seconds", "category", "error"]) else { return false }
        if let error = object["error"] {
            guard let fields = error as? [String: Any],
                  fields.isEmpty || Set(fields.keys) == ["domain", "code"] else { return false }
        }
        return true
    }
}
