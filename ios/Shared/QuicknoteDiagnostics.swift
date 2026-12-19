import BoundedDiagnostics
import Core
import Foundation

// App-specific storage and labels stay outside the reusable package.
enum QuicknoteDiagnostics {
    enum Role: String, CaseIterable, Sendable {
        case app, control, host
    }

    enum AudioOperation: String, CaseIterable, Sendable {
        case setCategory, setActive, allowHaptics, prepareRecordingFile, recorderConstructor
        case prepareToRecord, protectRecordingFile, record, cleanupPreparation
        case removePreparationFile, deactivateSession, readProtection, reopenFile
        case closeReopenedFile, encodingError
    }

    static let appGroup = Bundle.main.object(forInfoDictionaryKey: "QuicknoteGroup") as? String
    static let errorDomains: Set<String> = [NSCocoaErrorDomain, NSPOSIXErrorDomain, NSOSStatusErrorDomain]
    static let configuration = try? JournalConfiguration(
        identifier: "QN-DIAGNOSTICS-D35",
        operations: Set(AudioOperation.allCases.map(\.rawValue)),
        components: Set(Role.allCases.map(\.rawValue)),
        errorDomains: errorDomains,
        maximumEvents: 128, maximumLineBytes: 512,
        protection: .afterFirstUnlock
    )

    static func nativeCode(_ error: (any Error)?) -> DiagnosticErrorCode {
        guard let error, !(error is RecordingFailure), type(of: error) is NSError.Type else { return .unavailable }
        // Do not bridge Swift errors: conversion can request payload dictionaries.
        let native = error as NSError
        guard errorDomains.contains(native.domain) else { return .unavailable }
        return .native(domain: native.domain, code: native.code)
    }

    static func makeAudioEvent(_ operation: AudioOperation, stage: DiagnosticStage,
                               role: Role, monotonicNanoseconds: UInt64?,
                               flag: Bool? = nil, error: (any Error)? = nil) -> DiagnosticEvent {
        let code: DiagnosticErrorCode? = switch stage {
        case .returnedFalse: .unavailable
        case .failed: nativeCode(error)
        case .entered, .succeeded, .observation: nil
        }
        return DiagnosticEvent(component: role.rawValue, operation: operation.rawValue, stage: stage,
                               monotonicNanoseconds: monotonicNanoseconds, flag: flag, error: code)
    }

    static func audio(_ operation: AudioOperation, stage: DiagnosticStage,
                      flag: Bool? = nil, error: (any Error)? = nil) {
        let captured = DiagnosticRecorder.monotonicClock()
        let role: Role = switch Bundle.main.bundleURL.pathExtension {
        case "app": .app
        case "appex": .control
        default: .host
        }
        let event = makeAudioEvent(operation, stage: stage, role: role,
                                   monotonicNanoseconds: captured, flag: flag, error: error)
        append(event)
    }

    static func readout(_ result: JournalReadResult) -> String {
        guard let configuration else {
            return "QN-DIAGNOSTICS-D35: configuration unavailable; no stage evidence.\nQN-READ-D45: configuration-unavailable."
        }
        return result.summary(configuration: configuration)
            + "\nQN-READ-D45: read-boundary observation only."
            + "\nBoolean false is not a native error. Timing is NOT file duration."
            + "\nUnavailable, invalid or capacity-limited data is inconclusive. Bounded I/O can affect scheduling; not hard realtime."
    }

    static func summary() -> String {
        readout(journal()?.read() ?? .unavailable(.containerUnavailable))
    }

    private static func append(_ event: DiagnosticEvent) {
        _ = journal()?.append(event)
    }

    private static func journal() -> DiagnosticJournal? {
        guard let configuration, let appGroup,
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: appGroup) else { return nil }
        return DiagnosticJournal(url: container.appendingPathComponent("diagnostics-D35-v1.jsonl"),
                                 configuration: configuration)
    }
}
