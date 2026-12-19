import SwiftUI
import WidgetKit

/// Entry point of the control-extension target: hosts the Lock Screen /
/// Control Center recording control and the recording Live Activity UI.
@main
struct QuicknoteProbeControlBundle: WidgetBundle {
    var body: some Widget {
        RecordingControlWidget()
        RecordingLiveActivityWidget()
    }
}
