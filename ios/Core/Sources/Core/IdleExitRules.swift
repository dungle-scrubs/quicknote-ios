import Foundation

/// Inputs the exit decision observes. The adapter feeds one per change it
/// sees: engine phase transitions, scene moves between background and
/// foreground, delivery busy or settled, a banner's delayed dismissal
/// pending and later resolved, and the launch itself.
public enum IdleExitEvent: Equatable, Sendable {
    case launched
    case scene(background: Bool)
    case phase(RecorderState.Phase)
    case deliveryBusy(Bool)
    case bannerDismissalPending(recordingID: UUID, dismissalDelay: Duration)
    case bannerDismissalResolved(recordingID: UUID)
}

/// Decides when an idle Quicknote may end its own process. A Lock Screen
/// press is refused the microphone by an already-running process but allowed
/// by a fresh launch, so every press must find the app not running; the
/// timing rules here keep that true while the process still unwinds what a
/// note started. The rules are pure: every event arrives with the instant it
/// happened, no clock is read inside, and the answers are deadlines the
/// adapter sleeps to.
public struct IdleExitRules: Sendable {
    /// After any change: time for the request the engine just finished to
    /// unwind and return from the intent's `perform` (observed under 0.3 s).
    public static let quietPeriod: Duration = .seconds(0.5)
    /// A fresh launch stays quiet this long before the exit may fire, so the
    /// press that launched the process reaches the engine first (on the
    /// phone it arrived under a second after the press).
    public static let launchQuietPeriod: Duration = .seconds(2)
    /// After a hand stop the Shortcuts runner waits out a fixed 3 s SessionKit
    /// timeout after `perform` returns before reporting success (measured on
    /// the phone at 3.0 s); no trial log shows an exit inside that window, so
    /// the process outlasts it. An auto-stopped note has no runner waiting
    /// and skips this hold.
    public static let handStopQuietPeriod: Duration = .seconds(4)
    /// A banner ending the process no longer outlives reopens the app when
    /// iOS removes it, so a delayed ending holds the exit until its removal
    /// arrives. This slack past the dismissal date bounds the wait when the
    /// removal never arrives.
    public static let dismissalBoundSlack: Duration = .seconds(2)

    private var lastChange: ContinuousClock.Instant?
    private var idle = true
    private var background = false
    private var deliveryBusy = false
    private var handStopPending = false
    private var launchQuietUntil: ContinuousClock.Instant?
    private var handStopQuietUntil: ContinuousClock.Instant?
    private var pendingDismissals: [UUID: ContinuousClock.Instant] = [:]

    public init() {}

    /// Records one event. A change restarts the quiet period, so the exit
    /// only follows one that held throughout; a banner observation does not,
    /// because the exit it releases owns no request still unwinding. Busy
    /// and the scene are re-fed live before every exit decision, so feeding
    /// an unchanged value must reset nothing.
    public mutating func send(_ event: IdleExitEvent, now: ContinuousClock.Instant) {
        switch event {
        case .launched:
            launchQuietUntil = now + Self.launchQuietPeriod
            lastChange = now
        case .scene(let background):
            guard self.background != background else { return }
            self.background = background
            lastChange = now
        case .phase(let phase):
            if case .idle = phase {
                idle = true
                if handStopPending {
                    handStopPending = false
                    handStopQuietUntil = now + Self.handStopQuietPeriod
                }
            } else {
                idle = false
                // A hand stop's runner waits out its SessionKit timeout
                // after `perform` returns; the hold below keeps the process
                // past it.
                if case .stopping(_, _, _, reason: .userRequest) = phase {
                    handStopPending = true
                }
            }
            lastChange = now
        case .deliveryBusy(let busy):
            guard deliveryBusy != busy else { return }
            deliveryBusy = busy
            lastChange = now
        case .bannerDismissalPending(let recordingID, let dismissalDelay):
            pendingDismissals[recordingID] = now + dismissalDelay + Self.dismissalBoundSlack
        case .bannerDismissalResolved(let recordingID):
            pendingDismissals[recordingID] = nil
        }
    }

    /// The earliest instant the process may end, or nil while a state that
    /// only a new event can change still holds it (recording, foreground, a
    /// settling delivery). Later deadlines win; an instant already passed
    /// means the process may end now.
    public func earliestExit() -> ContinuousClock.Instant? {
        guard idle, background, !deliveryBusy, let lastChange else { return nil }
        var earliest = lastChange + Self.quietPeriod
        if let launchQuietUntil { earliest = max(earliest, launchQuietUntil) }
        if let handStopQuietUntil { earliest = max(earliest, handStopQuietUntil) }
        for bound in pendingDismissals.values { earliest = max(earliest, bound) }
        return earliest
    }

    /// Whether the process may end at `now`.
    public func mayExit(now: ContinuousClock.Instant) -> Bool {
        earliestExit().map { $0 <= now } ?? false
    }

    /// Whether the process must stay runnable for work in flight, even when
    /// no exit is due: an idle background wait, or a delivery settling in
    /// any scene.
    public func holdsProcess() -> Bool {
        idleInBackground || deliveryBusy
    }

    public var idleInBackground: Bool {
        idle && background
    }
}
