import BoundedDiagnostics
import Darwin
import Foundation
import XCTest

final class DiagnosticsTests: XCTestCase {
    private var directory: URL!
    private var url: URL { directory.appendingPathComponent("fixture.jsonl") }

    override func setUpWithError() throws {
        directory = URL(fileURLWithPath: #filePath).standardizedFileURL.deletingLastPathComponent()
            .appendingPathComponent(".owned-metadata-fixtures", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
    }

    override func tearDownWithError() throws {
        if let directory { try FileManager.default.removeItem(at: directory) }
    }

    private func config(count: Int = 64, lineBytes: Int = 512, identifier: String = "Fixture") throws -> JournalConfiguration {
        try JournalConfiguration(identifier: identifier, operations: ["prepare", "record"],
                                 components: ["app", "widget"], categories: ["unavailable"],
                                 errorDomains: ["NSCocoaErrorDomain"], maximumEvents: count,
                                 maximumLineBytes: lineBytes)
    }

    private func event(stamp: UInt64? = 1_000_000_000, flag: Bool? = nil, seconds: Double? = nil,
                       error: DiagnosticErrorCode? = nil, component: String = "app",
                       operation: String = "prepare", category: String? = nil) -> DiagnosticEvent {
        DiagnosticEvent(component: component, operation: operation, stage: .entered,
                        monotonicNanoseconds: stamp, flag: flag, seconds: seconds,
                        category: category, error: error)
    }

    private func writeFixture(_ data: Data) throws {
        try data.write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    private func assertUnavailable(_ result: JournalReadResult, file: StaticString = #filePath, line: UInt = #line) {
        guard case .unavailable = result else {
            XCTFail("Expected unavailable read", file: file, line: line)
            return
        }
    }

    private func data(_ events: [DiagnosticEvent], configuration: JournalConfiguration) throws -> Data {
        var result = configuration.header
        for event in events {
            result.append(try JSONEncoder().encode(event))
            result.append(0x0A)
        }
        return result
    }

    func testRoundTrip() throws {
        let configuration = try config()
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        XCTAssertEqual(journal.read(), .absent)
        let first = event(flag: false, seconds: 0, error: .unavailable)
        XCTAssertEqual(journal.append(first), .appended)
        XCTAssertEqual(journal.read(), .events([first]))
    }

    func testIndependentWritersPreserveOrder() throws {
        let configuration = try config()
        let first = DiagnosticJournal(url: url, configuration: configuration)
        let second = DiagnosticJournal(url: url, configuration: configuration)
        let a = event()
        let b = event(stamp: 2_000_000_000, component: "widget", operation: "record")
        XCTAssertEqual(first.append(a), .appended)
        XCTAssertEqual(second.append(b), .appended)
        XCTAssertEqual(first.read(), .events([a, b]))
    }

    func testConfigurationIsReusable() throws {
        let configuration = try JournalConfiguration(identifier: "OtherProject", operations: ["renderFrame"],
                                                     components: ["renderer"], maximumEvents: 3)
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        let value = DiagnosticEvent(component: "renderer", operation: "renderFrame", stage: .succeeded,
                                    monotonicNanoseconds: 123, flag: true)
        XCTAssertEqual(journal.append(value), .appended)
        XCTAssertEqual(journal.read(), .events([value]))
        XCTAssertTrue(journal.read().summary(configuration: configuration).hasPrefix("OtherProject"))
    }

    func testCapturedClockIsInjectedBeforeStorage() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        let recorder = DiagnosticRecorder(journal: journal, component: "app", clock: { 42 })
        XCTAssertEqual(recorder.record("prepare", stage: .entered), .appended)
        XCTAssertEqual(journal.read(), .events([event(stamp: 42)]))
    }

    func testUnavailableClockRemainsUnavailable() throws {
        let configuration = try config()
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        let recorder = DiagnosticRecorder(journal: journal, component: "app", clock: { 0 })
        XCTAssertEqual(recorder.record("prepare", stage: .entered), .appended)
        XCTAssertEqual(journal.read(), .events([event(stamp: nil)]))
        XCTAssertTrue(journal.read().summary(configuration: configuration).contains("clock-unavailable"))
    }

    func testClockRegressionIsNotAnElapsedDuration() {
        XCTAssertTrue(event(stamp: 2).line(origin: 3).hasPrefix("clock-unavailable"))
    }

    func testBooleanFalseIsNotDropped() throws {
        let configuration = try config()
        let value = event(flag: false)
        XCTAssertEqual(DiagnosticJournal.decode(try data([value], configuration: configuration), configuration: configuration), .events([value]))
        XCTAssertTrue(value.line(origin: value.monotonicNanoseconds).contains("flag=false"))
    }

    func testNativeCodeWithoutFreeFormDescription() throws {
        let configuration = try config()
        let value = event(error: .native(domain: "NSCocoaErrorDomain", code: -17))
        XCTAssertEqual(DiagnosticJournal.decode(try data([value], configuration: configuration), configuration: configuration), .events([value]))
        XCTAssertTrue(value.line(origin: 0).contains("domain=NSCocoaErrorDomain code=-17"))
    }

    func testUnknownNativeErrorIsExplicit() {
        XCTAssertTrue(event(error: .unavailable).line(origin: 0).contains("native-error-unavailable"))
    }

    func testMaximumCapacityNeverOverwrites() throws {
        let configuration = try config(count: 2)
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        XCTAssertEqual(journal.append(event()), .appended)
        XCTAssertEqual(journal.append(event(stamp: 2)), .appended)
        let before = try Data(contentsOf: url)
        XCTAssertEqual(journal.append(event(stamp: 3)), .capacityReached)
        XCTAssertEqual(try Data(contentsOf: url), before)
        XCTAssertTrue(journal.read().summary(configuration: configuration).contains("Capacity reached"))
    }

    func testEncodedLineBoundIsEnforcedBeforeCreationAndOnDecode() throws {
        let token = String(repeating: "x", count: 64)
        let configuration = try JournalConfiguration(identifier: "Fixture", operations: [token],
                                                     components: [token], errorDomains: [token],
                                                     maximumLineBytes: 128)
        let value = event(error: .native(domain: token, code: 1), component: token, operation: token)
        let bytes = try data([value], configuration: configuration)
        XCTAssertLessThan(bytes.count, configuration.maximumBytes)
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        XCTAssertEqual(journal.append(value), .invalidEvent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
        XCTAssertEqual(DiagnosticJournal.decode(bytes, configuration: configuration), .invalid)
    }

    func testPartialValidRecordIsRetainedWithoutRepair() throws {
        let configuration = try config()
        var bytes = configuration.header
        bytes.append(try JSONEncoder().encode(event()))
        try writeFixture(bytes)
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        XCTAssertEqual(journal.read(), .invalid)
        XCTAssertEqual(journal.append(event(stamp: 2)), .invalidJournal)
        XCTAssertEqual(try Data(contentsOf: url), bytes)
    }

    func testReadOnlySummaryCreatesNothing() throws {
        let configuration = try config()
        let journal = DiagnosticJournal(url: url, configuration: configuration)
        XCTAssertTrue(journal.read().summary(configuration: configuration).contains("no journal created"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testCreatedFileIsPrivate() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.append(event()), .appended)
        var info = stat()
        XCTAssertEqual(lstat(url.path, &info), 0)
        XCTAssertEqual(info.st_mode & 0o777, 0o600)
        XCTAssertEqual(info.st_nlink, 1)
    }

    func testExistingInvalidFileIsUntouched() throws {
        let sentinel = Data("PUBLIC-MOCK-SENTINEL\n".utf8)
        try writeFixture(sentinel)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.read(), .invalid)
        XCTAssertEqual(journal.append(event()), .invalidJournal)
        XCTAssertEqual(try Data(contentsOf: url), sentinel)
    }

    func testMismatchedJournalIdentifierIsNotReset() throws {
        let old = try config(identifier: "PreviousFixture")
        let before = try data([event()], configuration: old)
        try writeFixture(before)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.read(), .invalid)
        XCTAssertEqual(journal.append(event()), .invalidJournal)
        XCTAssertEqual(try Data(contentsOf: url), before)
    }

    func testSymlinkIsRejectedWithoutTouchingTarget() throws {
        let target = directory.appendingPathComponent("target.jsonl")
        let sentinel = Data("PUBLIC-MOCK-TARGET\n".utf8)
        try sentinel.write(to: target)
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: target)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        assertUnavailable(journal.read())
        XCTAssertEqual(journal.append(event()), .unavailable)
        XCTAssertEqual(try Data(contentsOf: target), sentinel)
    }

    func testBrokenSymlinkIsRejected() throws {
        try FileManager.default.createSymbolicLink(at: url, withDestinationURL: directory.appendingPathComponent("absent.jsonl"))
        let journal = DiagnosticJournal(url: url, configuration: try config())
        assertUnavailable(journal.read())
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testHardLinkIsRejected() throws {
        try writeFixture(try data([event()], configuration: config()))
        let target = directory.appendingPathComponent("second.jsonl")
        XCTAssertEqual(Darwin.link(url.path, target.path), 0)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.read(), .unavailable(.fileLinkCountRejected(links: 2)))
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testInsecureFileModeIsRejected() throws {
        try writeFixture(try data([event()], configuration: config()))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.read(), .unavailable(.fileModeRejected(mode: 0o644)))
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testFIFOIsRejectedWithoutBlocking() throws {
        XCTAssertEqual(mkfifo(url.path, 0o600), 0)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        assertUnavailable(journal.read())
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testDirectoryIsRejected() throws {
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        assertUnavailable(journal.read())
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testSymlinkParentIsRejected() throws {
        let linked = directory.appendingPathComponent("linked", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: directory)
        let journal = DiagnosticJournal(url: linked.appendingPathComponent("fixture.jsonl"), configuration: try config())
        assertUnavailable(journal.read())
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testWritableByOthersParentIsRejected() throws {
        try FileManager.default.setAttributes([.posixPermissions: 0o702], ofItemAtPath: directory.path)
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.read(), .unavailable(.parentModeRejected(mode: 0o702)))
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testNonFileURLIsRejected() throws {
        let journal = DiagnosticJournal(url: URL(string: "https://example.invalid/fixture.jsonl")!, configuration: try config())
        XCTAssertEqual(journal.read(), .unavailable(.parentLocationRejected))
        XCTAssertEqual(journal.append(event()), .unavailable)
    }

    func testLockContentionDoesNotBlockOrAppend() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.append(event()), .appended)
        let descriptor = Darwin.open(url.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        XCTAssertEqual(flock(descriptor, LOCK_EX | LOCK_NB), 0)
        XCTAssertEqual(journal.append(event(stamp: 2)), .busy)
        XCTAssertEqual(journal.read(), .unavailable(.fileOpenFailed(errno: EWOULDBLOCK)))
        XCTAssertEqual(flock(descriptor, LOCK_UN), 0)
        XCTAssertEqual(journal.read(), .events([event()]))
    }

    func testUnapprovedOperationIsRejectedBeforeCreation() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.append(event(operation: "unapproved")), .invalidEvent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testUnapprovedComponentIsRejectedBeforeCreation() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.append(event(component: "unapproved")), .invalidEvent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testUnapprovedDomainIsRejectedBeforeCreation() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.append(event(error: .native(domain: "UnapprovedDomain", code: 1))), .invalidEvent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testUnapprovedCategoryIsRejectedBeforeCreation() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        XCTAssertEqual(journal.append(event(category: "unapproved")), .invalidEvent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidNumericObservationsAreRejected() throws {
        let journal = DiagnosticJournal(url: url, configuration: try config())
        for seconds in [-1, Double.nan, Double.infinity] {
            XCTAssertEqual(journal.append(event(seconds: seconds)), .invalidEvent)
        }
        XCTAssertEqual(journal.append(event(stamp: 0)), .invalidEvent)
        XCTAssertFalse(FileManager.default.fileExists(atPath: url.path))
    }

    func testInvalidConfigurationIdentifiers() {
        for identifier in ["", "../path", "has space", "line\nbreak", String(repeating: "x", count: 65)] {
            XCTAssertThrowsError(try config(identifier: identifier))
        }
        XCTAssertThrowsError(try JournalConfiguration(identifier: "Fixture", operations: [], components: ["app"]))
        XCTAssertThrowsError(try JournalConfiguration(identifier: "Fixture", operations: ["prepare"], components: ["/path"]))
    }

    func testInvalidConfigurationBounds() {
        for count in [0, 129, Int.max] { XCTAssertThrowsError(try config(count: count)) }
        for size in [0, 127, 1025, Int.max] { XCTAssertThrowsError(try config(lineBytes: size)) }
    }

    func testEmptyValidJournalDecodes() throws {
        let configuration = try config()
        XCTAssertEqual(DiagnosticJournal.decode(configuration.header, configuration: configuration), .events([]))
    }

    func testTruncatedAndOversizedDataAreInvalid() throws {
        let configuration = try config()
        let valid = try data([event()], configuration: configuration)
        XCTAssertEqual(DiagnosticJournal.decode(valid.dropLast(), configuration: configuration), .invalid)
        XCTAssertEqual(DiagnosticJournal.decode(Data(repeating: 0, count: configuration.maximumBytes + 1), configuration: configuration), .invalid)
        XCTAssertEqual(DiagnosticJournal.decode(Data(), configuration: configuration), .invalid)
    }

    func testOverCapacityDataIsInvalid() throws {
        let configuration = try config(count: 1)
        XCTAssertEqual(DiagnosticJournal.decode(try data([event(), event()], configuration: configuration), configuration: configuration), .invalid)
    }

    func testUnknownFieldsAndMalformedTypesAreRejected() throws {
        let configuration = try config()
        let original = try XCTUnwrap(JSONSerialization.jsonObject(with: JSONEncoder().encode(event())) as? [String: Any])
        for extra in ["message", "path", "userInfo", "recordingID"] {
            var value = original
            value[extra] = "PUBLIC-MOCK-UNAPPROVED"
            var bytes = configuration.header
            bytes.append(try JSONSerialization.data(withJSONObject: value))
            bytes.append(0x0A)
            XCTAssertEqual(DiagnosticJournal.decode(bytes, configuration: configuration), .invalid)
        }
        for mutation in [["stage": "unsupported"], ["flag": "not-a-boolean"], ["error": ["domain": "NSCocoaErrorDomain"]], ["error": ["domain": "NSCocoaErrorDomain", "code": 1, "message": "PUBLIC-MOCK"]]] as [[String: Any]] {
            let value = original.merging(mutation) { _, replacement in replacement }
            var bytes = configuration.header
            bytes.append(try JSONSerialization.data(withJSONObject: value))
            bytes.append(0x0A)
            XCTAssertEqual(DiagnosticJournal.decode(bytes, configuration: configuration), .invalid)
        }
    }

    func testEmptyLineIsNotARecord() throws {
        let configuration = try config()
        var bytes = configuration.header
        bytes.append(0x0A)
        XCTAssertEqual(DiagnosticJournal.decode(bytes, configuration: configuration), .invalid)
    }

    func testSummaryRetainsEvidenceLimits() throws {
        let configuration = try config()
        let summary = JournalReadResult.events([event()]).summary(configuration: configuration)
        XCTAssertTrue(summary.contains("missing events prove nothing"))
        XCTAssertTrue(summary.contains("not hardware capture"))
        XCTAssertFalse(summary.contains(url.path))
    }
}
