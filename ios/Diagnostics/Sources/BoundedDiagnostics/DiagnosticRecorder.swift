import Darwin

public struct DiagnosticRecorder: Sendable {
    public let journal: DiagnosticJournal
    public let component: String
    private let clock: @Sendable () -> UInt64?

    public init(journal: DiagnosticJournal, component: String,
                clock: @escaping @Sendable () -> UInt64? = { DiagnosticRecorder.monotonicClock() }) {
        self.journal = journal
        self.component = component
        self.clock = clock
    }

    @discardableResult
    public func record(_ operation: String, stage: DiagnosticStage, flag: Bool? = nil,
                       seconds: Double? = nil, category: String? = nil,
                       error: DiagnosticErrorCode? = nil) -> JournalAppendResult {
        let captured = clock()
        let event = DiagnosticEvent(component: component, operation: operation, stage: stage,
                                    monotonicNanoseconds: captured == 0 ? nil : captured,
                                    flag: flag, seconds: seconds, category: category, error: error)
        return journal.append(event)
    }

    public static func monotonicClock() -> UInt64? {
        let stamp = clock_gettime_nsec_np(CLOCK_MONOTONIC_RAW)
        return stamp == 0 ? nil : stamp
    }
}
