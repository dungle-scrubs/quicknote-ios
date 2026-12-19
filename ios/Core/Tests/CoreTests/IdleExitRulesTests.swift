import Core
import Foundation
import Testing

/// Events are fed at fixed instants; the answers are deadlines, so every
/// test compares against worked-out times, never against a value the rules
/// themselves compute.
@Suite(.timeLimit(.minutes(1)))
struct IdleExitRulesTests {
    private let launch = ContinuousClock.now
    private let recordingID = UUID()

    /// A background launch that is already idle: the state every exit
    /// decision starts from, with the launch quiet period in force.
    private func idleBackgroundRules(sent events: [(ContinuousClock.Instant, IdleExitEvent)] = []) -> IdleExitRules {
        var rules = IdleExitRules()
        rules.send(.launched, now: launch)
        rules.send(.scene(background: true), now: launch)
        rules.send(.phase(.idle), now: launch)
        for (instant, event) in events { rules.send(event, now: instant) }
        return rules
    }

    // A send starts with no settle yield the moment the engine publishes
    // idle, and the adapter re-reads busy and the scene live before every
    // exit decision: a changed value restarts the quiet floor, and re-feeding
    // an unchanged one must leave the exit where it was.
    @Test func busyTurningTrueAfterIdleHoldsTheExitUntilItTurnsFalse() {
        var rules = idleBackgroundRules()
        rules.send(.phase(.idle), now: launch + .seconds(3))
        rules.send(.deliveryBusy(true), now: launch + .seconds(3))
        #expect(rules.earliestExit() == nil)
        #expect(!rules.mayExit(now: launch + .seconds(30)))
        rules.send(.deliveryBusy(false), now: launch + .seconds(6))
        #expect(!rules.mayExit(now: launch + .seconds(6.4)))
        #expect(rules.earliestExit() == launch + .seconds(6.5))
        #expect(rules.mayExit(now: launch + .seconds(6.5)))
    }

    @Test func reFeedingAnUnchangedInputLeavesTheExitWhereItWas() {
        var rules = idleBackgroundRules()
        #expect(rules.earliestExit() == launch + .seconds(2))
        rules.send(.deliveryBusy(false), now: launch + .seconds(5))
        rules.send(.scene(background: true), now: launch + .seconds(6))
        #expect(rules.earliestExit() == launch + .seconds(2))
        #expect(rules.mayExit(now: launch + .seconds(2)))
    }

    @Test func aChangedInputRestartsTheQuietFloor() {
        var rules = idleBackgroundRules()
        rules.send(.scene(background: false), now: launch + .seconds(3))
        #expect(rules.earliestExit() == nil)
        rules.send(.scene(background: true), now: launch + .seconds(4))
        #expect(rules.earliestExit() == launch + .seconds(4.5))
        #expect(!rules.mayExit(now: launch + .seconds(4.4)))
        #expect(rules.mayExit(now: launch + .seconds(4.5)))
    }

    @Test func launchQuietPeriodOutlastsTheQuietPeriod() {
        let rules = idleBackgroundRules()
        #expect(rules.earliestExit() == launch + .seconds(2))
        #expect(!rules.mayExit(now: launch + .seconds(1)))
        #expect(rules.mayExit(now: launch + .seconds(2)))
    }

    @Test func foregroundNeverEnds() {
        var rules = IdleExitRules()
        rules.send(.launched, now: launch)
        rules.send(.scene(background: false), now: launch)
        rules.send(.phase(.idle), now: launch)
        #expect(rules.earliestExit() == nil)
        #expect(!rules.mayExit(now: launch + .seconds(30)))
    }

    @Test func recordingHoldsTheProcessUntilIdleAgain() {
        let recording = RecorderState.Phase.recording(id: recordingID, startedAt: launch, activity: .active)
        var rules = idleBackgroundRules()
        rules.send(.phase(recording), now: launch + .seconds(3))
        #expect(rules.earliestExit() == nil)
        #expect(!rules.holdsProcess())
        rules.send(.phase(.idle), now: launch + .seconds(9))
        #expect(rules.earliestExit() == launch + .seconds(9.5))
    }

    @Test func deliveryWorkHoldsTheProcessInEitherScene() {
        var rules = idleBackgroundRules()
        rules.send(.deliveryBusy(true), now: launch + .seconds(3))
        #expect(rules.earliestExit() == nil)
        #expect(rules.holdsProcess())
        rules.send(.scene(background: false), now: launch + .seconds(4))
        #expect(rules.holdsProcess())
        rules.send(.deliveryBusy(false), now: launch + .seconds(5))
        #expect(!rules.holdsProcess())
    }

    @Test func handStopHoldOutlastsTheQuietPeriod() {
        let stopping = RecorderState.Phase.stopping(id: recordingID, startedAt: launch, activity: .active,
                                                    reason: .userRequest)
        var rules = idleBackgroundRules()
        rules.send(.phase(stopping), now: launch + .seconds(3))
        rules.send(.phase(.idle), now: launch + .seconds(4))
        #expect(rules.earliestExit() == launch + .seconds(8))
        #expect(!rules.mayExit(now: launch + .seconds(7)))
        #expect(rules.mayExit(now: launch + .seconds(8)))
    }

    @Test func autoStoppedNoteSkipsTheHandStopHold() {
        let stopping = RecorderState.Phase.stopping(id: recordingID, startedAt: launch, activity: .active,
                                                    reason: .autoStop(.pauseAfterSpeech))
        var rules = idleBackgroundRules()
        rules.send(.phase(stopping), now: launch + .seconds(3))
        rules.send(.phase(.idle), now: launch + .seconds(4))
        #expect(rules.earliestExit() == launch + .seconds(4.5))
    }

    // A banner ended with a dismissal delay leaves the screen only when iOS
    // removes it. The note ends 4 s after launch, past the launch quiet
    // period, so from there only the dismissal hold and its bound decide.
    @Test(arguments: [(Duration.seconds(1), 3.0), (Duration.seconds(3), 5.0)])
    func endingWithADismissalDelayHoldsTheExitUntilTheBannerLeaves(endingDelay: Duration, boundFromEnd: Double) {
        var rules = idleBackgroundRules()
        rules.send(.bannerDismissalPending(recordingID: recordingID, dismissalDelay: endingDelay),
                   now: launch + .seconds(4))
        #expect(!rules.mayExit(now: launch + .seconds(4.6)))
        #expect(rules.earliestExit() == launch + .seconds(4) + endingDelay + .seconds(2))
        #expect(!rules.mayExit(now: launch + .seconds(4 + boundFromEnd - 0.1)))
        #expect(rules.mayExit(now: launch + .seconds(4 + boundFromEnd)))
    }

    @Test func theDismissalReleasesTheHoldAtOnce() {
        var rules = idleBackgroundRules()
        rules.send(.bannerDismissalPending(recordingID: recordingID, dismissalDelay: .seconds(1)),
                   now: launch + .seconds(4))
        #expect(!rules.mayExit(now: launch + .seconds(4.9)))
        rules.send(.bannerDismissalResolved(recordingID: recordingID), now: launch + .seconds(5))
        #expect(rules.earliestExit()! <= launch + .seconds(5))
        #expect(rules.mayExit(now: launch + .seconds(5)))
    }

    @Test func aDismissalThatNeverArrivesEndsAtTheBound() {
        var rules = idleBackgroundRules()
        rules.send(.bannerDismissalPending(recordingID: recordingID, dismissalDelay: .seconds(1)),
                   now: launch + .seconds(4))
        #expect(!rules.mayExit(now: launch + .seconds(6.9)))
        #expect(rules.mayExit(now: launch + .seconds(7)))
    }

    @Test func aHandStopHoldOutlastsTheDismissal() {
        let stopping = RecorderState.Phase.stopping(id: recordingID, startedAt: launch, activity: .active,
                                                    reason: .userRequest)
        var rules = idleBackgroundRules()
        rules.send(.phase(stopping), now: launch + .seconds(4))
        rules.send(.bannerDismissalPending(recordingID: recordingID, dismissalDelay: .seconds(1)),
                   now: launch + .seconds(4))
        rules.send(.phase(.idle), now: launch + .seconds(4.5))
        rules.send(.bannerDismissalResolved(recordingID: recordingID), now: launch + .seconds(5))
        #expect(!rules.mayExit(now: launch + .seconds(5)))
        #expect(rules.earliestExit() == launch + .seconds(8.5))
        #expect(rules.mayExit(now: launch + .seconds(8.5)))
    }

    @Test func aRecordingThatStartsWhileADismissalIsPendingNeverEndsIt() {
        let recording = RecorderState.Phase.recording(id: recordingID, startedAt: launch, activity: .active)
        var rules = idleBackgroundRules()
        rules.send(.bannerDismissalPending(recordingID: recordingID, dismissalDelay: .seconds(1)),
                   now: launch + .seconds(4))
        #expect(!rules.mayExit(now: launch + .seconds(4.7)))
        rules.send(.phase(recording), now: launch + .seconds(4.8))
        #expect(rules.earliestExit() == nil)
        rules.send(.phase(.idle), now: launch + .seconds(9))
        #expect(rules.earliestExit() == launch + .seconds(9.5))
        #expect(rules.mayExit(now: launch + .seconds(9.5)))
    }

    @Test func launchQuietStillWinsOverAnEarlyDismissal() {
        var rules = idleBackgroundRules()
        rules.send(.bannerDismissalPending(recordingID: recordingID, dismissalDelay: .seconds(1)),
                   now: launch + .seconds(0.5))
        rules.send(.bannerDismissalResolved(recordingID: recordingID), now: launch + .seconds(1.5))
        #expect(rules.earliestExit() == launch + .seconds(2))
        #expect(!rules.mayExit(now: launch + .seconds(1.9)))
        #expect(rules.mayExit(now: launch + .seconds(2)))
    }
}
