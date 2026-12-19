import ActivityKit
import Core
import Foundation

/// Live Activity payload for a probe recording. Carries recording status and
/// the start time only - never audio, transcript, or note content.
public struct RecordingActivityAttributes: ActivityAttributes {
    /// Recording and delivery share one status vocabulary at the banner seam.
    public typealias Status = RecordingActivityStatus

    public struct ContentState: Hashable, Codable, Sendable {
        public var status: Status
        public var startedAt: Date?

        public init(status: Status, startedAt: Date?) {
            self.status = status
            self.startedAt = startedAt
        }
    }

    public init() {}
}
