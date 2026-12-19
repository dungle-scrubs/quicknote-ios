import Foundation

public enum RecordingActivityStatus: Hashable, Codable, Sendable {
    case recording
    case stopped
    case doneTalking
    /// A note the no-speech rule ended: nothing was said, so nothing sends.
    case nothingHeard
    case sending
    case sent
    case saved
}

/// The recorder's ending selects the delivery opening while a delivery owns
/// the banner; without a delivery it selects the final content and dismissal.
public enum LiveActivityEnding: Equatable, Sendable {
    case doneTalking
    case nothingHeard
    case immediate
    case sent
    case saved

    public var finalStatus: RecordingActivityStatus {
        switch self {
        case .immediate: .stopped
        case .doneTalking: .doneTalking
        case .nothingHeard: .nothingHeard
        case .sent: .sent
        case .saved: .saved
        }
    }

    /// Nil means immediate dismissal; a terminal message stays briefly.
    public var dismissalDelay: TimeInterval? {
        switch self {
        case .doneTalking: DeliveryBannerTiming.doneTalkingEnding
        case .nothingHeard, .sent: DeliveryBannerTiming.terminal
        case .saved: DeliveryBannerTiming.savedEnding
        case .immediate: nil
        }
    }

    public static func deliveryOutcome(_ outcome: FirstAttemptOutcome, handedOff: Bool,
                                       receiverConfigured: Bool) -> LiveActivityEnding? {
        guard receiverConfigured else { return nil }
        return switch outcome {
        case .completed: .sent
        case .failed, .backgroundTimeExpired: handedOff ? .saved : .immediate
        }
    }
}

enum DeliveryBannerTiming {
    static let doneTalking: Duration = .seconds(1.5)
    static let minimumSending: Duration = .seconds(1.5)
    static let openingTimeout: Duration = .seconds(2)
    /// Sent and Nothing heard stay just long enough to confirm the
    /// outcome: a banner the process no longer outlives reopens the app when
    /// iOS dismisses it.
    static let terminal: TimeInterval = 1
    /// A Done talking note that cannot send has no further stage to wait
    /// for, so its ending keeps the longer read.
    static let doneTalkingEnding: TimeInterval = 3
    /// Saved says more than a delivered note: its line is longer, and it
    /// tells the owner the note has not reached the Mac yet, so it keeps
    /// the longer read.
    static let savedEnding: TimeInterval = 3
    static let sendingStale: TimeInterval = 30
}

public protocol DeliveryActivityEffecting: LiveActivityEffecting {
    func update(recordingID: UUID, status: RecordingActivityStatus, staleDate: Date?) async
}

/// Keeps a finalized note's banner alive independently of the recorder, so
/// delivery never keeps the microphone or the recording state busy.
@MainActor
public final class DeliveryLiveActivity: LiveActivityEffecting {
    private let activity: any DeliveryActivityEffecting
    private let delay: @Sendable (Duration) async throws -> Void
    private let timeout: @Sendable (Duration) async throws -> Void
    private let now: @Sendable () -> Date
    private var delivery: (id: UUID, opening: AsyncStream<LiveActivityEnding>.Continuation, sending: Task<Void, Never>)?

    /// `timeout` bounds the wait for the recorder's ending, apart from the
    /// banner's own holds in `delay`.
    public init(activity: any DeliveryActivityEffecting,
                delay: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                timeout: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
                now: @escaping @Sendable () -> Date = { Date() }) {
        self.activity = activity
        self.delay = delay
        self.timeout = timeout
        self.now = now
    }

    public func reconcile() async -> Result<Bool, RecordingFailure> {
        await activity.reconcile()
    }

    public func start(recordingID: UUID, onEnd: @escaping @Sendable () async -> Void) async -> Result<Void, RecordingFailure> {
        if let previous = delivery {
            delivery = nil
            previous.sending.cancel()
            previous.opening.finish()
            await activity.end(recordingID: previous.id, ending: .immediate)
        }
        return await activity.start(recordingID: recordingID, onEnd: onEnd)
    }

    public func end(recordingID: UUID, ending: LiveActivityEnding) async {
        if let current = delivery, current.id == recordingID {
            current.opening.yield(ending)
            current.opening.finish()
            return
        }
        await activity.end(recordingID: recordingID, ending: ending)
    }

    public func beginDelivery(recordingID: UUID) async {
        let (openings, opening) = AsyncStream<LiveActivityEnding>.makeStream(bufferingPolicy: .bufferingNewest(1))
        let timeout = timeout
        let sending = Task {
            // A recorder ending that never arrives must not hold the banner,
            // and the exit behind it: after the bound it opens on Sending.
            let first = await withTaskGroup(of: LiveActivityEnding?.self) { group in
                group.addTask {
                    for await ending in openings { return ending }
                    return nil
                }
                group.addTask {
                    do { try await timeout(DeliveryBannerTiming.openingTimeout) } catch { return nil }
                    return .immediate
                }
                defer { group.cancelAll() }
                return await group.next() ?? nil
            }
            guard let ending = first, !Task.isCancelled else { return }
            if ending == .doneTalking {
                await activity.update(recordingID: recordingID, status: .doneTalking, staleDate: nil)
                do { try await delay(DeliveryBannerTiming.doneTalking) } catch { return }
            }
            guard !Task.isCancelled else { return }
            await activity.update(recordingID: recordingID, status: .sending,
                                  staleDate: now().addingTimeInterval(DeliveryBannerTiming.sendingStale))
            do { try await delay(DeliveryBannerTiming.minimumSending) } catch { return }
        }
        delivery = (recordingID, opening, sending)
    }

    public func finishDelivery(recordingID: UUID, ending: LiveActivityEnding) async {
        guard let current = delivery, current.id == recordingID else { return }
        await current.sending.value
        guard delivery?.id == recordingID else { return }
        // End before letting go: a press in between finds this delivery and
        // ends it first, instead of finding the banner still owned.
        await activity.end(recordingID: recordingID, ending: ending)
        if delivery?.id == recordingID { delivery = nil }
    }
}
