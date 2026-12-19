import Core

extension DeliveryLiveActivity {
    @MainActor static let shared = DeliveryLiveActivity(activity: SystemLiveActivityController.shared)
}

extension RecorderEngine {
    /// The outbox wrapper wraps the system recorder directly, so only a stop
    /// the system recorder confirms leaves the capture sendable, and the
    /// delivery runtime sends it from there.
    @MainActor static let shared = RecorderEngine(
        recorder: OutboxRecorder(
            recorder: SystemAudioRecorder(),
            outbox: CaptureStorage.outbox,
            deliverer: DeliveryRuntime.shared
        ),
        activity: DeliveryLiveActivity.shared
    )
}
