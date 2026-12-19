import Core
import SwiftUI
@MainActor
@Observable
final class RecordingModel {
    private(set) var state = RecorderState.idle
    private(set) var setupFailure: RecordingFailure?
    private(set) var settingUp = false

    private let engine: RecorderEngine
    private var observer: Task<Void, Never>?

    init(engine: RecorderEngine = .shared) {
        self.engine = engine
    }

    func startObserving() async {
        guard observer == nil else { return }
        state = await engine.currentState()
        observer = Task { [weak self] in
            guard let self else { return }
            for await next in await engine.stateStream() {
                self.state = next
            }
        }
    }

    func requestStart() {
        Task {
            do { _ = try await engine.requestStart().outcome() }
            catch { state = await engine.currentState() }
        }
    }

    func requestStop() {
        Task {
            do { _ = try await engine.requestStop().outcome() }
            catch { state = await engine.currentState() }
        }
    }

    func setupMicrophone() {
        guard !settingUp else { return }
        settingUp = true
        Task {
            switch await SystemAudioRecorder.setupMicrophone() {
            case .success: setupFailure = nil
            case .failure(let failure): setupFailure = failure
            }
            settingUp = false
        }
    }
}

struct RecordingScreen: View {
    @State private var model = RecordingModel()
    @State private var outbox = OutboxModel()
    @State private var diagnosticReadout: DiagnosticReadout?
    @Environment(\.scenePhase) private var scenePhase

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    StatusCard(state: model.state)
                    Controls(model: model)
                    Button("Set up microphone") { model.setupMicrophone() }
                        .disabled(model.settingUp || model.state.phase != .idle)
                    Text("Set up permission here before using the Lock Screen control. Recordings stop at a 2-minute test cutoff. A recording with no speech in its first 6 seconds stops and is deleted, not sent. Each note sends itself to your receiver when it ends; a note that cannot reach the receiver is kept and sent later by iOS, with nothing for you to do.")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    if let failure = model.setupFailure ?? model.state.lastError {
                        FailureBanner(failure: failure)
                    }
                    OutboxSection(model: outbox, recordingActive: model.state.phase != .idle)
                    Button("Show diagnostics") {
                        diagnosticReadout = DiagnosticReadout(title: "Diagnostics", text: QuicknoteDiagnostics.summary())
                    }
                }
                .padding()
            }
            .onChange(of: scenePhase, initial: true) { _, phase in
                if phase == .active { outbox.refresh() }
            }
            .onChange(of: model.state.phase) { _, phase in
                if phase == .idle { outbox.refresh() }
            }
            .sheet(item: $diagnosticReadout) { readout in
                NavigationStack {
                    ScrollView {
                        Text(readout.text)
                            .font(.caption.monospaced())
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding()
                    }
                    .navigationTitle(readout.title)
                    .toolbar {
                        ToolbarItem(placement: .confirmationAction) {
                            Button("Done") { diagnosticReadout = nil }
                        }
                    }
                }
            }
            .navigationTitle("Quicknote")
        }
        .task {
            await model.startObserving()
        }
    }
}

private struct DiagnosticReadout: Identifiable {
    let title: String
    let text: String
    var id: String { title + "\n" + text }
}

private struct StatusCard: View {
    let state: RecorderState

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: iconName)
                .font(.system(size: 44))
                .foregroundStyle(iconColor)
                .contentTransition(.symbolEffect(.replace))
            Text(summary)
                .font(.title3.weight(.semibold))
            if case .recording(_, let startedAt, _) = state.phase {
                ElapsedTimeText(startedAt: startedAt)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 28)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 16))
        .animation(.default, value: state)
    }

    private var iconName: String {
        switch state.phase {
        case .idle: "mic.slash"
        case .starting, .startingRecorder: "mic.badge.xmark"
        case .recording: "mic.fill"
        case .stopping: "stop.circle"
        }
    }

    private var iconColor: Color {
        switch state.phase {
        case .idle: .secondary
        case .starting, .startingRecorder: .orange
        case .recording: .red
        case .stopping: .orange
        }
    }

    private var summary: String {
        switch state.phase {
        case .idle: "Idle"
        case .starting: "Preparing indication"
        case .startingRecorder: "Starting microphone"
        case .recording: "Recording"
        case .stopping(_, _, _, let reason): "Stopping (\(reason.label))"
        }
    }
}

private struct ElapsedTimeText: View {
    let startedAt: ContinuousClock.Instant

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let elapsed = startedAt.duration(to: ContinuousClock().now)
            Text("Elapsed \(elapsed.formatted(.time(pattern: .minuteSecond)))")
                .font(.body.monospacedDigit())
                .foregroundStyle(.secondary)
        }
    }
}

private struct Controls: View {
    let model: RecordingModel

    var body: some View {
        HStack(spacing: 16) {
            Button {
                model.requestStart()
            } label: {
                Label("Start", systemImage: "record.circle")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .tint(.red)
            .disabled(!canStart)

            Button {
                model.requestStop()
            } label: {
                Label("Stop", systemImage: "stop.fill")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.bordered)
            .disabled(!canStop)
        }
        .controlSize(.large)
    }

    private var canStart: Bool {
        if case .idle = model.state.phase { return true }
        return false
    }

    private var canStop: Bool {
        switch model.state.phase {
        case .starting, .startingRecorder, .recording: return true
        case .idle, .stopping: return false
        }
    }
}

private struct FailureBanner: View {
    let failure: RecordingFailure

    var body: some View {
        Label {
            Text(failure.userMessage)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill")
        }
        .font(.footnote)
        .foregroundStyle(.red)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(12)
        .background(.red.opacity(0.1), in: RoundedRectangle(cornerRadius: 10))
    }
}

extension StopReason {
    var label: String {
        switch self {
        case .userRequest: "your request"
        case .safetyCutoff: "2-minute cutoff"
        case .liveActivityFailed: "Live Activity unavailable"
        case .autoStop(.pauseAfterSpeech): "silence after speech"
        case .autoStop(.noSpeech): "no speech"
        }
    }
}


#Preview("idle") {
    RecordingScreen()
}
