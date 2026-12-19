import Core
import Foundation
import WidgetKit

/// The corner control's state, shared between the app process and the
/// control extension through the app group the diagnostics journal already
/// uses. The app writes the marker through `RecordingControlRefresher` on
/// every start, stop and process end and asks the system to reload the
/// control when the marker turns off; the extension's value provider reads
/// the marker when the system renders or reloads the control. No entitlement
/// or capability beyond that app group is involved.
enum RecordingControlState {
    /// The placed corner control keeps its kind; a different string would orphan it.
    static let kind = "org.quicknote.capture.recording-control"
    private static let isRecordingKey = "recordingControlIsRecording"

    /// The marker the value provider reads; off when the app group is
    /// unreachable, for example before the first unlock.
    static func isRecording() -> Bool {
        guard let group = QuicknoteDiagnostics.appGroup else { return false }
        return UserDefaults(suiteName: group)?.bool(forKey: isRecordingKey) ?? false
    }

    /// Publishes the state: the marker is written on every change, and the
    /// control reloads only when the value becomes false. A start does not
    /// reload: the system's own toggle already shows on, and a reload would
    /// launch the widget extension while the banner needs it. Called
    /// only on change, so one note reloads once, at its stop; the launch
    /// publish and the process-end reload are unchanged.
    static func setRecording(_ recording: Bool) {
        guard let group = QuicknoteDiagnostics.appGroup, let defaults = UserDefaults(suiteName: group) else { return }
        defaults.set(recording, forKey: isRecordingKey)
        if !recording {
            ControlCenter.shared.reloadControls(ofKind: kind)
        }
    }
}

/// The app-side half of the corner control's state: keeps the shared marker
/// in step with the engine, so a stale marker never outlives its recording.
/// The control reloads when recording ends, not when it starts: the system's
/// toggle already shows on the moment recording starts, and a start reload
/// would launch the widget extension while the banner needs it. Every
/// launch yields the engine's idle state first, which also clears a marker
/// left stale by a process that died mid-recording.
@MainActor
final class RecordingControlRefresher {
    static let shared = RecordingControlRefresher()

    private var started = false
    private var published: Bool?

    func start(engine: RecorderEngine = .shared) {
        guard !started else { return }
        started = true
        Task { [weak self] in
            for await state in await engine.stateStream() {
                guard let self else { return }
                if case .idle = state.phase {
                    self.publish(false)
                } else {
                    self.publish(true)
                }
            }
        }
    }

    private func publish(_ recording: Bool) {
        guard recording != published else { return }
        published = recording
        RecordingControlState.setRecording(recording)
    }
}
