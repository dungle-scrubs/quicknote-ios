import SwiftUI
import WidgetKit

struct RecordingControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: RecordingControlState.kind, provider: RecordingControlProvider()) { isRecording in
            ControlWidgetToggle(isOn: isRecording, action: ToggleRecordingIntent()) {
                Label("Quicknote", systemImage: "mic.fill")
            }
        }
        .displayName("Quicknote")
        .description("Starts a note, or stops the note in progress.")
    }
}

/// Supplies the control's value in the extension process: the marker the
/// app process keeps in step on every start, stop and process end.
private struct RecordingControlProvider: ControlValueProvider {
    var previewValue: Bool { false }

    func currentValue() async throws -> Bool {
        RecordingControlState.isRecording()
    }
}
