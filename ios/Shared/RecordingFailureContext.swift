import Core
import Foundation

@MainActor
enum RecordingFailureContext {
    // Supplied by the app, so shared extension code does not access UIApplication.
    static var protectedDataAvailable: (@MainActor () -> Bool)?

    static func describe(step: String, error: (any Error)? = nil) -> String {
        let protection = protectedDataAvailable?().description ?? "unknown"
        let native: String
        if let error, !(error is RecordingFailure) {
            let value = error as NSError
            native = "domain=\(value.domain); code=\(value.code)"
        } else {
            native = "domain=not-provided; code=not-provided; nativeError=not-provided"
        }
        return "[step=\(step); \(native); protectedDataAvailable=\(protection)]"
    }
}
