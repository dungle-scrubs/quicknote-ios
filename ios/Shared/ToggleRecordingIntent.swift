import AppIntents
import Core
import Foundation

/// The corner control's toggle action. The system flips the toggle and
/// delivers the state it shows; the engine's own phase decides instead, so a
/// value left stale by a lost process never turns a press into a no-op.
struct ToggleRecordingIntent: SetValueIntent, AudioRecordingIntent, LiveActivityIntent {
    static var title: LocalizedStringResource { "Start or Stop Quicknote" }
    static var supportedModes: IntentModes { .background }
    static var authenticationPolicy: IntentAuthenticationPolicy { .alwaysAllowed }

    /// Required by `SetValueIntent`; read only by the system's toggle.
    @Parameter(title: "Recording")
    var value: Bool

    func perform() async throws -> some IntentResult {
        do {
            _ = try await RecorderEngine.shared.toggle().outcome()
            return .result()
        } catch let failure {
            throw ControlIntentError(message: failure.userMessage)
        }
    }
}

private struct ControlIntentError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}
