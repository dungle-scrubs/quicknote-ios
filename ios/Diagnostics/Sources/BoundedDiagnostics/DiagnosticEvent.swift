import Foundation

public struct JournalConfiguration: Equatable, Sendable {
    public enum ValidationError: Error { case invalidIdentifier, invalidBounds }
    public enum Protection: Equatable, Sendable { case afterFirstUnlock, complete, completeUnlessOpen }

    public let identifier: String
    public let operations: Set<String>
    public let components: Set<String>
    public let categories: Set<String>
    public let errorDomains: Set<String>
    public let maximumEvents: Int
    public let maximumLineBytes: Int
    public let protection: Protection

    public init(identifier: String, operations: Set<String>, components: Set<String>,
                categories: Set<String> = [], errorDomains: Set<String> = [],
                maximumEvents: Int = 64, maximumLineBytes: Int = 512,
                protection: Protection = .afterFirstUnlock) throws {
        guard Self.isIdentifier(identifier), !operations.isEmpty, !components.isEmpty,
              [operations, components, categories, errorDomains].allSatisfy({ $0.allSatisfy(Self.isIdentifier) }) else {
            throw ValidationError.invalidIdentifier
        }
        guard (1...128).contains(maximumEvents), (128...1024).contains(maximumLineBytes) else {
            throw ValidationError.invalidBounds
        }
        self.identifier = identifier
        self.operations = operations
        self.components = components
        self.categories = categories
        self.errorDomains = errorDomains
        self.maximumEvents = maximumEvents
        self.maximumLineBytes = maximumLineBytes
        self.protection = protection
    }

    public var header: Data { Data("BDJ1 \(identifier)\n".utf8) }
    public var maximumBytes: Int { header.count + maximumEvents * maximumLineBytes }

    private static func isIdentifier(_ value: String) -> Bool {
        let bytes = Array(value.utf8)
        func letter(_ byte: UInt8) -> Bool { (65...90).contains(byte) || (97...122).contains(byte) }
        guard let first = bytes.first, letter(first), bytes.count <= 64 else { return false }
        return bytes.allSatisfy { letter($0) || (48...57).contains($0) || [45, 46, 95].contains($0) }
    }

    func accepts(_ event: DiagnosticEvent) -> Bool {
        guard operations.contains(event.operation), components.contains(event.component) else { return false }
        if let stamp = event.monotonicNanoseconds, stamp == 0 { return false }
        if let seconds = event.seconds, !seconds.isFinite || seconds < 0 { return false }
        if let category = event.category, !categories.contains(category) { return false }
        if let error = event.error {
            switch (error.domain, error.code) {
            case (nil, nil): break
            case (.some(let domain), .some):
                guard errorDomains.contains(domain) else { return false }
            default: return false
            }
        }
        return true
    }
}

public enum DiagnosticStage: String, Codable, Sendable {
    case entered, succeeded, failed, returnedFalse, observation
}

public struct DiagnosticErrorCode: Codable, Equatable, Sendable {
    public let domain: String?
    public let code: Int?

    private init(domain: String?, code: Int?) { self.domain = domain; self.code = code }
    public static let unavailable = Self(domain: nil, code: nil)
    public static func native(domain: String, code: Int) -> Self { Self(domain: domain, code: code) }
}

public struct DiagnosticEvent: Codable, Equatable, Sendable {
    public let component: String
    public let operation: String
    public let stage: DiagnosticStage
    public let monotonicNanoseconds: UInt64?
    public let flag: Bool?
    public let seconds: Double?
    public let category: String?
    public let error: DiagnosticErrorCode?

    public init(component: String, operation: String, stage: DiagnosticStage,
                monotonicNanoseconds: UInt64?, flag: Bool? = nil, seconds: Double? = nil,
                category: String? = nil, error: DiagnosticErrorCode? = nil) {
        self.component = component
        self.operation = operation
        self.stage = stage
        self.monotonicNanoseconds = monotonicNanoseconds
        self.flag = flag
        self.seconds = seconds
        self.category = category
        self.error = error
    }

    public func line(origin: UInt64?) -> String {
        let elapsed: String
        if let origin, let stamp = monotonicNanoseconds, stamp >= origin {
            elapsed = String(format: "+%.3fs", Double(stamp - origin) / 1e9)
        } else {
            elapsed = "clock-unavailable"
        }
        var line = "\(elapsed) \(component) \(operation).\(stage.rawValue)"
        if let flag { line += " flag=\(flag)" }
        if let seconds { line += " seconds=\(seconds)" }
        if let category { line += " category=\(category)" }
        if let error {
            if let domain = error.domain, let code = error.code {
                line += " domain=\(domain) code=\(code)"
            } else {
                line += " native-error-unavailable"
            }
        }
        return line
    }
}

public enum JournalReadFailure: Error, Equatable, Sendable {
    case containerUnavailable, parentLocationRejected
    case parentOpenFailed(errno: Int32), parentStatFailed(errno: Int32)
    case parentTypeRejected, parentOwnerRejected, parentModeRejected(mode: UInt16)
    case fileOpenFailed(errno: Int32), fileStatFailed(errno: Int32)
    case fileTypeRejected, fileLinkCountRejected(links: UInt64), fileOwnerRejected
    case fileModeRejected(mode: UInt16)
    case contentReadFailed(errno: Int32), contentReadShort(expected: Int, actual: Int)

    var line: String {
        switch self {
        case .containerUnavailable: return "container-unavailable"
        case .parentLocationRejected: return "parent-location-rejected"
        case .parentOpenFailed(let code): return "parent-open-failed errno=\(code)"
        case .parentStatFailed(let code): return "parent-stat-failed errno=\(code)"
        case .parentTypeRejected: return "parent-type-rejected"
        case .parentOwnerRejected: return "parent-owner-rejected"
        case .parentModeRejected(let mode): return "parent-mode-rejected mode=0\(String(mode, radix: 8))"
        case .fileOpenFailed(let code): return "file-open-failed errno=\(code)"
        case .fileStatFailed(let code): return "file-stat-failed errno=\(code)"
        case .fileTypeRejected: return "file-type-rejected"
        case .fileLinkCountRejected(let links): return "file-link-count-rejected links=\(links)"
        case .fileOwnerRejected: return "file-owner-rejected"
        case .fileModeRejected(let mode): return "file-mode-rejected mode=0\(String(mode, radix: 8))"
        case .contentReadFailed(let code): return "content-read-failed errno=\(code)"
        case .contentReadShort(let expected, let actual): return "content-read-short expected=\(expected) actual=\(actual)"
        }
    }
}

public enum JournalReadResult: Equatable, Sendable {
    case absent, invalid
    case unavailable(JournalReadFailure)
    case events([DiagnosticEvent])

    public func summary(configuration: JournalConfiguration) -> String {
        let heading = configuration.identifier
        switch self {
        case .absent: return heading + ": no journal created; no stage evidence."
        case .unavailable(let failure):
            return heading + ": journal unavailable; no stage evidence.\nRead check: " + failure.line
        case .invalid: return heading + ": journal invalid; no stage evidence."
        case .events(let events):
            return "\(heading)\n\(events.count)/\(configuration.maximumEvents) records\n"
                + events.map { $0.line(origin: events.first?.monotonicNanoseconds) }.joined(separator: "\n")
                + (events.count == configuration.maximumEvents ? "\nCapacity reached; later events may be missing." : "")
                + "\nBest effort: missing events prove nothing. Clock origin is the first stored event, not hardware capture."
        }
    }
}

public enum JournalAppendResult: Equatable, Sendable {
    case appended, capacityReached, invalidEvent, invalidJournal, busy, unavailable
}
