import ActivityKit
import SwiftUI
import WidgetKit

/// The Live Activity that must stay active throughout an
/// `AudioRecordingIntent` recording. Shows recording status and elapsed
/// time only - never audio, transcript, or note content.
struct RecordingLiveActivityWidget: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: RecordingActivityAttributes.self) { context in
            RecordingLockScreenView(state: context.state)
        } dynamicIsland: { context in
            DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    // contentTransition needs a driving animation; every
                    // region that changes with the status carries the same
                    // one the trailing regions use.
                    SquareStatusIcon(systemName: context.state.status.iconName,
                                     style: context.state.status.iconStyle)
                        .animation(.default, value: context.state.status)
                }
                DynamicIslandExpandedRegion(.center) {
                    Text(context.state.status.islandCenter)
                        .contentTransition(.opacity)
                        .animation(.default, value: context.state.status)
                }
                DynamicIslandExpandedRegion(.trailing) {
                    // The timer keeps its space and only fades, so the
                    // regions never reflow between statuses.
                    if let startedAt = context.state.startedAt {
                        ElapsedText(startedAt: startedAt)
                            .opacity(context.state.status == .recording ? 1 : 0)
                            .animation(.default, value: context.state.status)
                    }
                }
            } compactLeading: {
                SquareStatusIcon(systemName: context.state.status.compactIconName,
                                 style: context.state.status.compactIconColor)
                    .animation(.default, value: context.state.status)
            } compactTrailing: {
                if let startedAt = context.state.startedAt {
                    ElapsedText(startedAt: startedAt)
                        .monospacedDigit()
                        .opacity(context.state.status == .recording ? 1 : 0)
                        .animation(.default, value: context.state.status)
                }
            } minimal: {
                SquareStatusIcon(systemName: context.state.status.compactIconName,
                                 style: context.state.status.compactIconColor)
                    .animation(.default, value: context.state.status)
            }
        }
    }
}

private struct RecordingLockScreenView: View {
    let state: RecordingActivityAttributes.ContentState

    /// 32 pt fits `tray.and.arrow.down.fill`, the widest status symbol, at
    /// the icon's title2 size; the frame is square, the glyph centres in
    /// it, and ScaledMetric keeps the frame on that text-size scale.
    @ScaledMetric(relativeTo: .title2) private var iconSide = 32

    /// 40 pt holds any minutes-and-seconds value (32 pt in monospaced
    /// digits) with room to spare; ScaledMetric keeps the frame on the
    /// timer's own text-size scale.
    @ScaledMetric(relativeTo: .subheadline) private var timerWidth = 40

    /// The HIG (Live Activities, Specifications) lists the Lock Screen
    /// presentation as 84-160 pt tall, and this padded row is 64 pt at the
    /// default text size. The minimum keeps the row centred however the
    /// system places a shorter view; larger text sizes still grow it.
    private let lockScreenMinHeight: CGFloat = 84

    var body: some View {
        // One row: the icon's square frame centres vertically on it, the
        // headline and the timer share the headline's first text baseline,
        // and the minimum height below centres the padded row with as
        // much space above the content as below on every status.
        HStack(spacing: 14) {
            Image(systemName: state.status.iconName)
                .font(.title2)
                .foregroundStyle(state.status.iconStyle)
                .contentTransition(.opacity)
                .frame(width: iconSide, height: iconSide)
            HStack(alignment: .firstTextBaseline, spacing: 14) {
                Text(state.status.lockScreenHeadline)
                    .font(.headline)
                    .contentTransition(.opacity)
                    .layoutPriority(1)
                Spacer()
                // In a widget a timer Text fills the width it is offered,
                // which would wrap the headline, so a fixed frame pins it
                // to the trailing edge. It shows only while recording and
                // fades out after, leaving the longer end-of-note
                // headlines the whole row.
                if state.status == .recording, let startedAt = state.startedAt {
                    ElapsedText(startedAt: startedAt)
                        .font(.subheadline.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.trailing)
                        .frame(width: timerWidth, alignment: .trailing)
                }
            }
        }
        .animation(.default, value: state.status)
        .padding()
        .frame(minHeight: lockScreenMinHeight)
    }
}

/// A status icon centred in a fixed square frame: the treatment the
/// expanded island's leading region and both compact forms share, so those
/// regions never resize between statuses - only the glyph fades.
private struct SquareStatusIcon<Style: ShapeStyle>: View {
    let systemName: String
    let style: Style

    /// 24 pt fits `tray.and.arrow.down.fill`, the widest status symbol,
    /// at the body size these icons render at; ScaledMetric keeps the
    /// frame on that text-size scale.
    @ScaledMetric(relativeTo: .body) private var side = 24

    var body: some View {
        Image(systemName: systemName)
            .foregroundStyle(style)
            .contentTransition(.opacity)
            .frame(width: side, height: side)
    }
}

/// Self-updating elapsed-time text. The upper bound is the Live Activity's
/// own eight-hour ceiling; the probe's 2-minute cutoff ends recordings long
/// before it.
private struct ElapsedText: View {
    let startedAt: Date

    var body: some View {
        Text(
            timerInterval: startedAt...startedAt.addingTimeInterval(8 * 60 * 60),
            countsDown: false
        )
    }
}
