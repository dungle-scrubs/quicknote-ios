import Core
import Foundation
import Testing

private actor BannerActivity: DeliveryActivityEffecting {
    enum Event: Equatable {
        case started(UUID)
        case updated(UUID, RecordingActivityStatus, Date?)
        case ended(UUID, LiveActivityEnding)
    }
    var events: [Event] = []
    var delays: [Duration] = []
    let reconciliation: Result<Bool, RecordingFailure>

    init(reconciliation: Result<Bool, RecordingFailure> = .success(false)) {
        self.reconciliation = reconciliation
    }
    func waited(_ duration: Duration) { delays.append(duration) }
    func reconcile() async -> Result<Bool, RecordingFailure> { reconciliation }
    func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure> {
        events.append(.started(recordingID))
        return .success(())
    }
    func update(recordingID: UUID, status: RecordingActivityStatus, staleDate: Date?) async {
        events.append(.updated(recordingID, status, staleDate))
    }
    func end(recordingID: UUID, ending: LiveActivityEnding) async {
        events.append(.ended(recordingID, ending))
    }
}

private actor BannerPause {
    let entries: AsyncStream<Duration>
    private let continuation: AsyncStream<Duration>.Continuation
    private var release: (id: Int, continuation: CheckedContinuation<Void, Never>)?
    private var waits = 0

    init() {
        (entries, continuation) = AsyncStream<Duration>.makeStream()
    }
    /// A wait no test opens resumes itself after 5 s, so a broken order fails
    /// an expectation instead of hanging the run past its time limit.
    func wait(_ duration: Duration) async {
        waits += 1
        let id = waits
        Task { try? await Task.sleep(for: .seconds(5)); self.expire(id) }
        await withCheckedContinuation {
            release = (id, $0)
            continuation.yield(duration)
        }
    }
    func open() {
        release?.continuation.resume()
        release = nil
    }
    private func expire(_ id: Int) {
        guard release?.id == id else { return }
        open()
    }
}

/// Owns one banner at a time, as the system controller does, and holds the
/// first end open so a press can land while it is in flight.
private actor OwningActivity: DeliveryActivityEffecting {
    let firstEndBegan: AsyncStream<Void>
    private let began: AsyncStream<Void>.Continuation
    private var owned: UUID?
    private var held: CheckedContinuation<Void, Never>?
    private var holdNextEnd = true

    init() {
        (firstEndBegan, began) = AsyncStream<Void>.makeStream()
    }
    func reconcile() async -> Result<Bool, RecordingFailure> { .success(false) }
    func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure> {
        guard owned == nil else { return .failure(.liveActivityUnavailable("An activity is already owned")) }
        owned = recordingID
        return .success(())
    }
    func update(recordingID: UUID, status: RecordingActivityStatus, staleDate: Date?) async {}
    func end(recordingID: UUID, ending: LiveActivityEnding) async {
        if holdNextEnd {
            holdNextEnd = false
            began.yield()
            await withCheckedContinuation { held = $0 }
        }
        if owned == recordingID { owned = nil }
    }
    func releaseFirstEnd() {
        held?.resume()
        held = nil
    }
}

@Suite(.timeLimit(.minutes(1))) @MainActor
struct DeliveryLiveActivityTests {
    @Test func pressWhileTheFinishedBannerIsEndingStillStarts() async {
        let first = UUID()
        let second = UUID()
        let activity = OwningActivity()
        let banner = DeliveryLiveActivity(activity: activity, delay: { _ in })
        _ = await banner.start(recordingID: first, onEnd: {})
        await banner.beginDelivery(recordingID: first)
        await banner.end(recordingID: first, ending: .immediate)
        let finish = Task { await banner.finishDelivery(recordingID: first, ending: .sent) }
        var began = activity.firstEndBegan.makeAsyncIterator()
        await began.next()
        let started = await banner.start(recordingID: second, onEnd: {})
        await activity.releaseFirstEnd()
        await finish.value
        guard case .success = started else {
            Issue.record("the press did not start: \(started)")
            return
        }
    }

    @Test(arguments: [LiveActivityEnding.immediate, .doneTalking])
    func withoutDeliveryTheRecorderEndingIsUnchanged(ending: LiveActivityEnding) async {
        let id = UUID()
        let activity = BannerActivity()
        let banner = DeliveryLiveActivity(activity: activity)
        _ = await banner.start(recordingID: id, onEnd: {})
        await banner.end(recordingID: id, ending: ending)
        #expect(await activity.events == [.started(id), .ended(id, ending)])
    }

    @Test func newRecordingReplacesTheDeliveryBannerAndIgnoresItsLateOutcome() async {
        let first = UUID()
        let second = UUID()
        let activity = BannerActivity()
        let pause = BannerPause()
        let banner = DeliveryLiveActivity(activity: activity, delay: { await pause.wait($0) })
        var entries = pause.entries.makeAsyncIterator()
        _ = await banner.start(recordingID: first, onEnd: {})
        await banner.beginDelivery(recordingID: first)
        await banner.end(recordingID: first, ending: .doneTalking)
        #expect(await entries.next() == .seconds(1.5))
        _ = await banner.start(recordingID: second, onEnd: {})
        await pause.open()
        await banner.finishDelivery(recordingID: first, ending: .sent)
        await banner.end(recordingID: second, ending: .immediate)
        #expect(await activity.events == [
            .started(first), .updated(first, .doneTalking, nil), .ended(first, .immediate),
            .started(second), .ended(second, .immediate),
        ])
    }

    @Test func nextPressAfterFinishedDeliveryEndsNothingElse() async {
        let first = UUID()
        let second = UUID()
        let activity = BannerActivity()
        let banner = DeliveryLiveActivity(activity: activity, delay: { _ in })
        _ = await banner.start(recordingID: first, onEnd: {})
        await banner.beginDelivery(recordingID: first)
        await banner.end(recordingID: first, ending: .immediate)
        await banner.finishDelivery(recordingID: first, ending: .sent)
        let settled = await activity.events
        _ = await banner.start(recordingID: second, onEnd: {})
        #expect(await activity.events == settled + [.started(second)])
    }

    @Test func pressDuringDoneTalkingSuppressesTheWaitingOutcome() async {
        let first = UUID()
        let second = UUID()
        let activity = BannerActivity()
        let pause = BannerPause()
        let banner = DeliveryLiveActivity(activity: activity, delay: { await pause.wait($0) })
        var entries = pause.entries.makeAsyncIterator()
        _ = await banner.start(recordingID: first, onEnd: {})
        await banner.beginDelivery(recordingID: first)
        await banner.end(recordingID: first, ending: .doneTalking)
        #expect(await entries.next() == .seconds(1.5))
        let (finishing, signal) = AsyncStream<Void>.makeStream()
        let finish = Task { @MainActor in
            signal.yield(())
            await banner.finishDelivery(recordingID: first, ending: .sent)
        }
        var finishes = finishing.makeAsyncIterator()
        _ = await finishes.next()
        _ = await banner.start(recordingID: second, onEnd: {})
        await pause.open()
        await finish.value
        #expect(await activity.events == [
            .started(first), .updated(first, .doneTalking, nil), .ended(first, .immediate), .started(second),
        ])
    }

    @Test func sendingMinimumHoldsEvenWhenTheOutcomeIsAlreadyKnown() async {
        let id = UUID()
        let date = Date(timeIntervalSince1970: 1_000)
        let activity = BannerActivity()
        let pause = BannerPause()
        let banner = DeliveryLiveActivity(activity: activity, delay: { await pause.wait($0) }, now: { date })
        var entries = pause.entries.makeAsyncIterator()
        _ = await banner.start(recordingID: id, onEnd: {})
        await banner.beginDelivery(recordingID: id)
        await banner.end(recordingID: id, ending: .immediate)
        let finish = Task { await banner.finishDelivery(recordingID: id, ending: .sent) }
        #expect(await entries.next() == .seconds(1.5))
        #expect(await activity.events == [.started(id), .updated(id, .sending, date.addingTimeInterval(30))])
        await pause.open()
        await finish.value
        #expect(await activity.events == [
            .started(id), .updated(id, .sending, date.addingTimeInterval(30)), .ended(id, .sent),
        ])
    }

    @Test func deliveryWithoutARecorderEndingOpensOnSendingAfterTheBound() async {
        let id = UUID()
        let date = Date(timeIntervalSince1970: 1_000)
        let activity = BannerActivity()
        let banner = DeliveryLiveActivity(activity: activity, delay: { await activity.waited($0) },
                                          timeout: { await activity.waited($0) }, now: { date })
        _ = await banner.start(recordingID: id, onEnd: {})
        await banner.beginDelivery(recordingID: id)

        await banner.finishDelivery(recordingID: id, ending: .saved)

        #expect(await activity.events == [
            .started(id), .updated(id, .sending, date.addingTimeInterval(30)), .ended(id, .saved),
        ])
        #expect(await activity.delays == [.seconds(2), .seconds(1.5)])
    }

    @Test(arguments: [Result<Bool, RecordingFailure>.success(true), .failure(.liveActivityUnavailable("test"))])
    func reconciliationForwardsTheActivityResult(result: Result<Bool, RecordingFailure>) async {
        let banner = DeliveryLiveActivity(activity: BannerActivity(reconciliation: result))
        #expect(await banner.reconcile() == result)
    }

    @Test(arguments: [FirstAttemptOutcome.completed, .failed(.transport), .backgroundTimeExpired], [false, true])
    func unconfiguredReceiverDoesNotSettleADeliveryBanner(outcome: FirstAttemptOutcome, handedOff: Bool) {
        #expect(LiveActivityEnding.deliveryOutcome(outcome, handedOff: handedOff, receiverConfigured: false) == nil)
    }

    @Test func completedFirstAttemptEndsSent() {
        #expect(LiveActivityEnding.deliveryOutcome(.completed, handedOff: false, receiverConfigured: true) == .sent)
    }

    @Test(arguments: [FirstAttemptOutcome.failed(.transport), .failed(.sendInFlight), .backgroundTimeExpired])
    func handedOffAttemptEndsSaved(outcome: FirstAttemptOutcome) {
        #expect(LiveActivityEnding.deliveryOutcome(outcome, handedOff: true, receiverConfigured: true) == .saved)
    }

    @Test(arguments: [FirstAttemptOutcome.failed(.transport), .failed(.rejected(code: .invalidRequest, retryable: false)), .backgroundTimeExpired])
    func attemptWithoutHandoffEndsImmediately(outcome: FirstAttemptOutcome) {
        #expect(LiveActivityEnding.deliveryOutcome(outcome, handedOff: false, receiverConfigured: true) == .immediate)
    }

    @Test func sentLeavesAfterAboutASecondWhileSavedAndDoneTalkingStay() {
        #expect(LiveActivityEnding.sent.dismissalDelay == 1)
        #expect(LiveActivityEnding.saved.dismissalDelay == 3)
        #expect(LiveActivityEnding.doneTalking.dismissalDelay == 3)
        #expect(LiveActivityEnding.immediate.dismissalDelay == nil)
    }

    /// A no-speech note's ending holds the banner on the nothing-heard
    /// status for about a second, like a delivered note's terminal message.
    @Test func nothingHeardEndsOnANothingHeardStatusAfterAboutASecond() {
        #expect(LiveActivityEnding.nothingHeard.finalStatus == .nothingHeard)
        #expect(LiveActivityEnding.nothingHeard.dismissalDelay == 1)
    }

    @Test(arguments: [LiveActivityEnding.immediate, .doneTalking], [LiveActivityEnding.sent, .saved])
    func recorderEndingSelectsTheOpeningBeforeTheDeliveryOutcome(opening: LiveActivityEnding, ending: LiveActivityEnding) async {
        let id = UUID()
        let date = Date(timeIntervalSince1970: 1_000)
        let activity = BannerActivity()
        let banner = DeliveryLiveActivity(activity: activity, delay: { await activity.waited($0) }, now: { date })
        _ = await banner.start(recordingID: id, onEnd: {})
        await banner.beginDelivery(recordingID: id)
        await banner.end(recordingID: id, ending: opening)
        await banner.finishDelivery(recordingID: id, ending: ending)
        let introduction: [BannerActivity.Event] = opening == .doneTalking ? [.updated(id, .doneTalking, nil)] : []
        #expect(await activity.events == [.started(id)] + introduction + [
            .updated(id, .sending, date.addingTimeInterval(30)), .ended(id, ending),
        ])
        #expect(await activity.delays == (opening == .doneTalking ? [.seconds(1.5), .seconds(1.5)] : [.seconds(1.5)]))
    }
}
