import ActivityKit
import Core
import Foundation
import os

actor SystemLiveActivityController: DeliveryActivityEffecting {
    /// How an ended banner left the screen: the system removed it after the
    /// dismissal delay, or the bounded wait for that removal ran out.
    enum BannerDismissal: Sendable {
        case pending(recordingID: UUID, dismissalDelay: Duration)
        case dismissed(recordingID: UUID)
        case boundReached(recordingID: UUID)
    }

    static let shared = SystemLiveActivityController()

    private var owned: (recordingID: UUID, activityID: String)?
    private var observer: Task<Void, Never>?
    private var dismissalContinuations: [UUID: AsyncStream<BannerDismissal>.Continuation] = [:]
    private var dismissalWatches: [UUID: (stateWatch: Task<Void, Never>, bound: Task<Void, Never>)] = [:]
    private let logger = Logger(subsystem: "org.quicknote.capture", category: "activity")

    func reconcile() async -> Result<Bool, RecordingFailure> {
        logger.info("⬆️ reconcile probe indications")
        let activities = Activity<RecordingActivityAttributes>.activities
        let ids = activities.map(\.id)
        // Only a banner still showing a recording means a recording was cut
        // off. Done talking, Nothing heard, Sending, Sent or Saved left
        // behind by an exit or still fading out is cleared without costing
        // the press.
        let interrupted = activities.contains {
            [.active, .stale].contains($0.activityState) && $0.content.state.status == .recording
        }
        for id in ids { await Self.endActivity(id, ending: .immediate) }
        let remaining = Activity<RecordingActivityAttributes>.activities.filter { $0.activityState == .active }.map(\.id)
        guard remaining.isEmpty else {
            return .failure(.liveActivityUnavailable("Stale probe indications could not be ended"))
        }
        logger.info("⬇️ reconciliation completed - stale count=\(ids.count) interrupted=\(interrupted)")
        return .success(interrupted)
    }

    func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure> {
        logger.info("⬆️ start indication - id=\(recordingID, privacy: .public)")
        guard Bundle.main.bundleURL.pathExtension == "app" else {
            return .failure(.liveActivityUnavailable("The capture intent must execute in the app process"))
        }
        guard owned == nil else { return .failure(.liveActivityUnavailable("An activity is already owned")) }
        guard ActivityAuthorizationInfo().areActivitiesEnabled else {
            return .failure(.liveActivityUnavailable("Live Activities are disabled"))
        }
        do {
            let activity = try Activity<RecordingActivityAttributes>.request(
                attributes: RecordingActivityAttributes(),
                content: ActivityContent(state: RecordingActivityAttributes.ContentState(status: .recording, startedAt: Date()), staleDate: nil),
                pushType: nil
            )
            let id = activity.id
            guard activity.activityState == .active else {
                await Self.endActivity(id, ending: .immediate)
                return .failure(.liveActivityUnavailable("The indication did not become active"))
            }
            owned = (recordingID, id)
            observer = Task { await Self.observeActivity(id, onEnd: onEnd) }
            logger.info("✅ indication established - id=\(recordingID, privacy: .public)")
            return .success(())
        } catch {
            logger.error("❌ indication creation failed: \(error.localizedDescription, privacy: .private)")
            return .failure(.liveActivityUnavailable(error.localizedDescription))
        }
    }

    func update(recordingID: UUID, status: RecordingActivityStatus, staleDate: Date?) async {
        logger.info("⬆️ update indication - id=\(recordingID, privacy: .public) status=\(String(describing: status), privacy: .public)")
        guard let current = owned, current.recordingID == recordingID,
              let activity = Self.activity(current.activityID) else { return }
        var state = activity.content.state
        state.status = status
        await activity.update(ActivityContent(state: state, staleDate: staleDate))
        logger.info("⬇️ indication updated - id=\(recordingID, privacy: .public) status=\(String(describing: status), privacy: .public)")
    }

    func end(recordingID: UUID, ending: LiveActivityEnding) async {
        logger.info("⬆️ end indication - id=\(recordingID, privacy: .public) status=\(String(describing: ending.finalStatus), privacy: .public)")
        guard let current = owned, current.recordingID == recordingID else { return }
        owned = nil
        observer?.cancel()
        observer = nil
        await Self.endActivity(current.activityID, ending: ending)
        // A delayed ending keeps the banner on screen after this returns;
        // whoever decides the process end must wait for its dismissal.
        if let delay = ending.dismissalDelay {
            reportDismissal(.pending(recordingID: recordingID, dismissalDelay: .seconds(delay)))
            beginDismissalWatch(activityID: current.activityID, recordingID: recordingID, delay: .seconds(delay))
        }
        logger.info("⬇️ indication ended - id=\(recordingID, privacy: .public)")
    }

    /// Reports ended banners' dismissals to every subscriber: the pending
    /// ending first, then which way it left the screen.
    func dismissalStream() -> AsyncStream<BannerDismissal> {
        let id = UUID()
        let (stream, continuation) = AsyncStream<BannerDismissal>.makeStream(bufferingPolicy: .bufferingNewest(8))
        dismissalContinuations[id] = continuation
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeDismissalContinuation(id) }
        }
        return stream
    }

    private func removeDismissalContinuation(_ id: UUID) {
        dismissalContinuations[id] = nil
    }

    /// Reports ended banners' dismissals to every subscriber: the pending
    /// ending first, then which way it left the screen. Only the first
    /// resolution of a recording decides; the loser is cancelled, and a
    /// report that races past the cancellation finds no watch and is
    /// dropped, so "dismissed" and "bound reached" each mean what they say.
    private func reportDismissal(_ update: BannerDismissal) {
        switch update {
        case .pending:
            for continuation in dismissalContinuations.values { continuation.yield(update) }
        case .dismissed(let recordingID), .boundReached(let recordingID):
            guard let watch = dismissalWatches.removeValue(forKey: recordingID) else { return }
            watch.stateWatch.cancel()
            watch.bound.cancel()
            for continuation in dismissalContinuations.values { continuation.yield(update) }
        }
    }

    /// Watches for the system removing the ended banner as two independent
    /// tasks: one reports a `.dismissed` state it actually observes, the
    /// other only a bound that slept out, so neither finishing early stands
    /// in for the other and a stream that ignores cancellation cannot hold
    /// the bound's report hostage.
    private func beginDismissalWatch(activityID: String, recordingID: UUID, delay: Duration) {
        let reportDismissed: @Sendable () async -> Void = { [weak self] in
            await self?.reportDismissal(.dismissed(recordingID: recordingID))
        }
        let stateWatch = Task { await Self.watchForDismissedState(activityID: activityID, report: reportDismissed) }
        let bound = Task { [weak self] in
            try? await Task.sleep(for: delay + IdleExitRules.dismissalBoundSlack)
            guard !Task.isCancelled else { return }
            await self?.reportDismissal(.boundReached(recordingID: recordingID))
        }
        dismissalWatches[recordingID] = (stateWatch: stateWatch, bound: bound)
    }

    /// Reports a `.dismissed` state the system actually delivered. An
    /// activity missing from `Activity.activities`, or a state sequence
    /// that ends without one, reports nothing: the bound decides instead.
    private nonisolated static func watchForDismissedState(activityID: String,
                                                           report: @escaping @Sendable () async -> Void) async {
        guard let activity = activity(activityID) else { return }
        for await state in activity.activityStateUpdates {
            guard !Task.isCancelled else { return }
            if state == .dismissed {
                await report()
                return
            }
        }
    }

    private nonisolated static func activity(_ id: String) -> Activity<RecordingActivityAttributes>? {
        Activity<RecordingActivityAttributes>.activities.first(where: { $0.id == id })
    }

    private nonisolated static func endActivity(_ id: String, ending: LiveActivityEnding) async {
        guard let activity = activity(id) else { return }
        var final = activity.content.state
        final.status = ending.finalStatus
        await activity.end(ActivityContent(state: final, staleDate: nil), dismissalPolicy: ending.dismissalPolicy)
    }

    private nonisolated static func observeActivity(_ id: String, onEnd: @escaping @Sendable () async -> Void) async {
        guard let activity = activity(id) else {
            await onEnd()
            return
        }
        for await state in activity.activityStateUpdates {
            guard !Task.isCancelled else { return }
            if state == .ended || state == .dismissed {
                await onEnd()
                return
            }
        }
    }
}
