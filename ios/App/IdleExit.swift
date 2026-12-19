import Core
import Foundation
import OSLog
import UIKit

/// Ends the process whenever recording is idle and the app is in the
/// background. On iOS 27 a Lock Screen press is refused the microphone by an
/// already-running, suspended Quicknote but allowed by a fresh launch,
/// so every press must find the app not running. The exit also outlives an
/// ended banner: iOS removes a delayed ending on its own and reopens the
/// app to deliver that removal, and the reopened process cannot record
/// either. `IdleExitRules` owns when the exit may fire; this adapter feeds
/// it the changes it observes and sleeps to the deadline it answers.
@MainActor
final class IdleExit {
    static let shared = IdleExit()

    private let logger = Logger(subsystem: "org.quicknote.capture", category: "lifecycle")
    private var rules = IdleExitRules()
    private var started = false
    private var pending: Task<Void, Never>?
    private var backgroundTask: UIBackgroundTaskIdentifier = .invalid

    func start(engine: RecorderEngine = .shared) {
        guard !started else { return }
        started = true
        let now = ContinuousClock.now
        rules.send(.launched, now: now)
        rules.send(.scene(background: UIApplication.shared.applicationState == .background), now: now)
        rules.send(.deliveryBusy(DeliveryRuntime.shared.busy), now: now)
        for name in [UIApplication.didEnterBackgroundNotification, UIApplication.didBecomeActiveNotification] {
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] notification in
                let background = notification.name == UIApplication.didEnterBackgroundNotification
                Task { @MainActor in
                    guard let self else { return }
                    self.rules.send(.scene(background: background), now: ContinuousClock.now)
                    self.reconsider()
                }
            }
        }
        Task { [weak self] in
            for await state in await engine.stateStream() {
                guard let self else { return }
                self.rules.send(.phase(state.phase), now: ContinuousClock.now)
                self.reconsider()
            }
        }
        // An automatic send in flight is busy: the exit waits for the send
        // to settle, then the usual quiet period decides.
        Task { [weak self] in
            for await _ in DeliveryRuntime.shared.settleStream() {
                self?.rules.send(.deliveryBusy(DeliveryRuntime.shared.busy), now: ContinuousClock.now)
                self?.reconsider()
            }
        }
        // A banner ended with a dismissal delay leaves the screen only when
        // iOS removes it; delivering that removal to a process that already
        // ended reopens the app, so the exit holds until the report arrives.
        Task { [weak self] in
            for await update in await SystemLiveActivityController.shared.dismissalStream() {
                guard let self else { return }
                switch update {
                case .pending(let recordingID, let dismissalDelay):
                    self.rules.send(.bannerDismissalPending(recordingID: recordingID,
                                                           dismissalDelay: dismissalDelay),
                                    now: ContinuousClock.now)
                case .dismissed(let recordingID):
                    self.logger.notice("⬇️ banner dismissed - id=\(recordingID.uuidString, privacy: .public)")
                    self.rules.send(.bannerDismissalResolved(recordingID: recordingID), now: ContinuousClock.now)
                case .boundReached(let recordingID):
                    self.logger.notice("⏳ banner dismissal bound reached - id=\(recordingID.uuidString, privacy: .public)")
                    self.rules.send(.bannerDismissalResolved(recordingID: recordingID), now: ContinuousClock.now)
                }
                self.reconsider()
            }
        }
        reconsider()
    }

    /// Delivery busy turns true with no settle yield (a finalized capture
    /// starting its send, a queue recovery), and the scene reads background
    /// until `didBecomeActive`, so both are re-read live before every exit
    /// decision; the rules ignore an unchanged value, so a re-read never
    /// postpones the exit.
    private func feedLiveInputs() {
        let now = ContinuousClock.now
        rules.send(.scene(background: UIApplication.shared.applicationState == .background), now: now)
        rules.send(.deliveryBusy(DeliveryRuntime.shared.busy), now: now)
    }

    /// Any change restarts the quiet period, so the exit only follows one that held throughout.
    private func reconsider() {
        feedLiveInputs()
        pending?.cancel()
        pending = nil
        guard rules.holdsProcess() else {
            endBackgroundTask()
            return
        }
        if backgroundTask == .invalid {
            // Without it iOS can suspend the app first, and the exit would then run on the next press.
            backgroundTask = UIApplication.shared.beginBackgroundTask(withName: "idle exit") { [weak self] in
                self?.backgroundTimeExpired()
            }
        }
        let now = ContinuousClock.now
        guard let earliest = rules.earliestExit() else { return }
        guard earliest > now else {
            exitIfStillEligible()
            return
        }
        let clock = ContinuousClock()
        pending = Task { [weak self] in
            try? await Task.sleep(until: earliest, clock: clock)
            guard !Task.isCancelled else { return }
            self?.exitIfStillEligible()
        }
    }

    private func exitIfStillEligible() {
        feedLiveInputs()
        guard rules.mayExit(now: ContinuousClock.now) else {
            reconsider()
            return
        }
        endProcess()
    }

    /// Once this handler returns iOS suspends the process, and a suspended
    /// Quicknote cannot record on the next press. Delivery is handed
    /// off or cut short, so only a recording keeps the process.
    private func backgroundTimeExpired() {
        logger.notice("⏳ background time expired - idle=\(self.rules.idleInBackground, privacy: .public) deliveryBusy=\(DeliveryRuntime.shared.busy, privacy: .public)")
        DeliveryRuntime.shared.backgroundTimeExpired()
        guard rules.idleInBackground else {
            endBackgroundTask()
            return
        }
        endProcess()
    }

    private func endProcess() {
        logger.notice("🚪 idle in the background; ending the process so the next press is a fresh launch")
        // The engine is idle here, so the marker is already off; this reload
        // is the process-end half of the corner control's state.
        RecordingControlState.setRecording(false)
        exit(0)
    }

    private func endBackgroundTask() {
        guard backgroundTask != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTask)
        backgroundTask = .invalid
    }
}
