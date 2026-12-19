import ActivityKit
import Core
import SwiftUI

/// The banner's presentation, derived once from its status: the icon and
/// colour for the expanded island and Lock Screen, the grouped icon the
/// compact forms show, and the two text variants, after `StatusCard` in the
/// app screen. Every region reads these. Status and ending data live in Core.
extension RecordingActivityAttributes.Status {
    /// The icon the expanded island's leading region and the Lock Screen
    /// show.
    var iconName: String {
        switch self {
        case .recording: "mic.fill"
        case .stopped: "stop.circle"
        case .nothingHeard: "mic.slash.fill"
        case .doneTalking, .sent: "checkmark.circle.fill"
        case .sending: "arrow.up.circle.fill"
        case .saved: "tray.and.arrow.down.fill"
        }
    }

    /// A shape style, not a `Color`: stopped keeps the hierarchical
    /// `.secondary` the regions used before, which `Color.secondary` is not.
    var iconStyle: AnyShapeStyle {
        switch self {
        case .recording, .doneTalking, .sending, .sent, .saved: AnyShapeStyle(compactIconColor)
        case .stopped, .nothingHeard: AnyShapeStyle(HierarchicalShapeStyle.secondary)
        }
    }

    /// The icon the compact leading and minimal forms show, where recording
    /// and stopped keep the recording look.
    var compactIconName: String {
        switch self {
        case .recording, .stopped: "mic.fill"
        case .nothingHeard, .doneTalking, .sending, .sent, .saved: iconName
        }
    }

    var compactIconColor: Color {
        switch self {
        case .recording, .stopped: .red
        case .nothingHeard: .gray
        case .doneTalking, .sent: .green
        case .sending: .blue
        case .saved: .orange
        }
    }

    /// The headline on the Lock Screen banner.
    var lockScreenHeadline: String {
        switch self {
        case .recording: "Quicknote recording"
        case .stopped: "Quicknote recording stopped"
        case .doneTalking: "Done talking"
        case .nothingHeard: "Nothing heard"
        case .sending: "Sending"
        case .sent: "Sent"
        case .saved: "Saved, will send later"
        }
    }

    /// The text in the expanded island's center region.
    var islandCenter: String {
        switch self {
        case .recording: "Quicknote recording"
        case .stopped: "Recording stopped"
        case .doneTalking, .nothingHeard, .sending, .sent, .saved: lockScreenHeadline
        }
    }
}

extension LiveActivityEnding {
    /// A terminal message stays for its ending's dismissal delay before the
    /// system dismisses the banner.
    var dismissalPolicy: ActivityUIDismissalPolicy {
        if let dismissalDelay {
            .after(Date.now.addingTimeInterval(dismissalDelay))
        } else {
            .immediate
        }
    }
}
