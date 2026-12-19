import BackgroundTasks
import Core
import Foundation
import OSLog

@MainActor
final class BackgroundRefresh {
    static let shared = BackgroundRefresh()
    nonisolated static let identifier = QueuedDelivery.refreshIdentifier

    private var started = false
    private struct Active {
        let task: BGTask
        let operation: Task<Void, Never>
    }
    private var active: Active?

    private enum Outcome: String {
        case completed, queueRecovery, expired
        var success: Bool { self == .completed }
    }

    func start() {
        guard !started else { return }
        started = true
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: .main) { [weak self] task in
            MainActor.assumeIsolated { self?.run(task) }
        }
        guard registered else {
            DeliveryRuntime.logger.error("❌ refresh failed - category=registration")
            return
        }
        schedule()
    }

    private func schedule() {
        // iOS decides whether and when to grant a run; this is only a lower bound.
        Task.detached {
            let request = BGAppRefreshTaskRequest(identifier: Self.identifier)
            request.earliestBeginDate = Date().addingTimeInterval(15 * 60)
            do {
                if #available(iOS 27.0, *) {
                    try await BGTaskScheduler.shared.submitTaskRequest(request)
                } else {
                    try BGTaskScheduler.shared.submit(request)
                }
                DeliveryRuntime.logger.notice("✅ refresh scheduled")
            } catch {
                DeliveryRuntime.logger.error("❌ refresh failed - category=scheduling")
            }
        }
    }

    private func run(_ task: BGTask) {
        guard active == nil else {
            task.setTaskCompleted(success: false)
            return
        }
        DeliveryRuntime.logger.notice("📤 refresh start")
        schedule()
        let operation = Task {
            let success = await DeliveryRuntime.shared.refreshQueue()
            guard !Task.isCancelled else { return }
            finish(success ? .completed : .queueRecovery)
        }
        active = Active(task: task, operation: operation)
        task.expirationHandler = { [weak self, weak task] in
            Task { @MainActor in
                guard let self, self.active?.task === task else { return }
                self.active?.operation.cancel()
                self.finish(.expired)
            }
        }
    }

    private func finish(_ outcome: Outcome) {
        guard let active else { return }
        active.task.setTaskCompleted(success: outcome.success)
        self.active = nil
        DeliveryRuntime.logger.notice("✅ refresh end - category=\(outcome.rawValue, privacy: .public)")
    }
}
