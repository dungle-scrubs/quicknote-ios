@testable import Core
import Foundation
import Testing

/// The fields a discard failure logs (machine-made seam: the pure formatter
/// behind the log line, tested directly because the log itself has no
/// observable interface). Ids, categories and the errno number only: the
/// outbox's own refusal by name, and a storage failure with the errno it
/// failed with.
@Suite struct DiscardFailureLogFieldsTests {
    @Test func theRefusalIsNamedAndAStorageFailureCarriesItsErrno() {
        #expect(OutboxRecorder.discardFailureFields(CaptureOutbox.OutboxError.unavailable(5)) == "category=storage errno=5")
        #expect(OutboxRecorder.discardFailureFields(CaptureOutbox.OutboxError.alreadyRecorded) == "category=alreadyRecorded")
        #expect(OutboxRecorder.discardFailureFields(RecordingFailure.storageUnavailable("unrelated error")) == "category=storage")
    }
}
