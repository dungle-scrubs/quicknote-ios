import Core
import SwiftUI
import UIKit

@MainActor
@Observable
final class OutboxModel {
    enum Attempt: Equatable {
        case sending
        case failed(SendFailure)
    }

    private(set) var entries: [OutboxEntry] = []
    private(set) var attempts: [UUID: Attempt] = [:]
    private(set) var listUnavailable = false

    private let outbox: CaptureOutbox
    private let sender: CaptureSender

    init(outbox: CaptureOutbox = CaptureStorage.outbox, sender: CaptureSender = DeliveryRuntime.shared.sender) {
        self.outbox = outbox
        self.sender = sender
    }

    var isSending: Bool { attempts.values.contains(.sending) }

    /// Reads outbox records, which need protected data; skipped otherwise.
    func refresh() {
        let application = UIApplication.shared
        guard application.applicationState == .active, application.isProtectedDataAvailable else { return }
        do {
            entries = try outbox.entries()
            listUnavailable = false
        } catch CocoaError.fileReadNoSuchFile {
            entries = []
            listUnavailable = false
        } catch {
            listUnavailable = true
        }
    }

    func send(_ capture: CaptureIdentity, recordingActive: Bool) {
        let application = UIApplication.shared
        let conditions = SendConditions(
            appActive: application.applicationState == .active,
            protectedDataAvailable: application.isProtectedDataAvailable,
            recordingActive: recordingActive
        )
        attempts[capture.id] = .sending
        Task {
            switch await sender.send(capture, request: .manual(conditions)) {
            case .success:
                attempts[capture.id] = nil
            case .failure(let failure):
                attempts[capture.id] = .failed(failure)
            }
            refresh()
        }
    }
}

struct OutboxSection: View {
    let model: OutboxModel
    let recordingActive: Bool

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Captures")
                .font(.headline)
            if model.listUnavailable {
                Text("Captures cannot be listed right now. Unlock the phone and reopen the app.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else if model.entries.isEmpty {
                Text("No new captures yet.")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
            ForEach(model.entries, id: \.capture.id) { entry in
                CaptureRow(
                    entry: entry,
                    attempt: model.attempts[entry.capture.id],
                    canSend: !recordingActive && !model.isSending
                ) {
                    model.send(entry.capture, recordingActive: recordingActive)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct CaptureRow: View {
    let entry: OutboxEntry
    let attempt: OutboxModel.Attempt?
    let canSend: Bool
    let send: () -> Void

    var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                Text(entry.capture.capturedAt.formatted(date: .abbreviated, time: .standard))
                    .font(.subheadline.weight(.semibold))
                Label(status, systemImage: symbol)
                    .font(.footnote)
                    .foregroundStyle(color)
            }
            Spacer()
            if case .pending = entry.state {
                Button(retrying ? "Retry" : "Send", action: send)
                    .buttonStyle(.bordered)
                    .disabled(!canSend || attempt == .sending)
            }
        }
        .padding(12)
        .background(.fill.tertiary, in: RoundedRectangle(cornerRadius: 12))
    }

    private var retrying: Bool {
        if case .failed = attempt { return true }
        return false
    }

    private var status: String {
        switch (entry.state, attempt) {
        case (.delivered(let note), _): "Completed: \(note)"
        case (.pending, .sending): "Sending. Keep the app open."
        case (.pending, .failed(let failure)): "Still pending. \(failure.userMessage)"
        case (.pending, nil): "Pending"
        }
    }

    private var symbol: String {
        switch (entry.state, attempt) {
        case (.delivered, _): "checkmark.circle.fill"
        case (.pending, .sending): "arrow.up.circle"
        case (.pending, .failed): "exclamationmark.triangle.fill"
        case (.pending, nil): "clock"
        }
    }

    private var color: Color {
        switch (entry.state, attempt) {
        case (.delivered, _): .green
        case (.pending, .failed): .red
        default: .secondary
        }
    }
}

extension SendFailure {
    var userMessage: String {
        switch self {
        case .notConfigured: "No receiver address is configured in this build."
        case .appNotActive: "Open the app in the foreground to send."
        case .protectedDataUnavailable: "Unlock the phone to send."
        case .recordingActive: "Stop the recording before sending."
        case .sendInFlight: "Another capture is being sent."
        case .notFinalized: "This capture was not finalized and cannot be sent."
        case .audioUnreadable: "The capture file could not be read. It was kept."
        case .tooLarge: "The capture is larger than the receiver accepts. It was kept."
        case .transport: "The receiver could not be reached or the reply was lost. Retry when connected."
        case .rejected(let code, let retryable):
            retryable ? "The receiver could not finish (\(code.rawValue)). Retry later." : "The receiver refused this capture (\(code.rawValue))."
        case .invalidResponse: "The reply did not confirm this capture's note."
        case .deliveryNotRecorded: "The note was published but the phone could not record it. Retry to confirm."
        }
    }
}
