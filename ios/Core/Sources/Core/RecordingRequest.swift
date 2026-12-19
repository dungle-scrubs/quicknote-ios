import Foundation

/// A submitted request is not success. Its outcome waits for that request's effects.
public struct RecordingRequest: Sendable {
    let result: RecordingRequestResult

    init(result: RecordingRequestResult) { self.result = result }

    public func outcome() async throws(RecordingFailure) -> RecorderOutcome {
        try await result.value().get()
    }
}

actor RecordingRequestResult {
    private var completed: Result<RecorderOutcome, RecordingFailure>?
    private var waiters: [CheckedContinuation<Result<RecorderOutcome, RecordingFailure>, Never>] = []

    func value() async -> Result<RecorderOutcome, RecordingFailure> {
        if let completed { return completed }
        return await withCheckedContinuation { waiters.append($0) }
    }

    func complete(_ result: Result<RecorderOutcome, RecordingFailure>) {
        guard completed == nil else { return }
        completed = result
        for waiter in waiters { waiter.resume(returning: result) }
        waiters.removeAll()
    }
}
