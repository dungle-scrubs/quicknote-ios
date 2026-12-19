import Core
import Foundation

/// The system owns these file uploads after the process exits. Delegate
/// callbacks are serialized on the main queue, including the finish-events
/// callback, so reply persistence finishes before the system handler runs.
@MainActor
final class BackgroundURLSession: NSObject, BackgroundDeliverySession, URLSessionDataDelegate {
    static let identifier = "org.quicknote.capture.delivery"

    var completed: ((QueuedCapture, BackgroundDeliveryReply) -> Void)?
    var finishedEvents: (() -> Void)?
    private enum Reply {
        case body(Data)
        case oversized
    }
    private var replies: [Int: Reply] = [:]
    private static let maxReplyBytes = 64 * 1024

    private lazy var session: URLSession = {
        let configuration = URLSessionConfiguration.background(withIdentifier: Self.identifier)
        configuration.sessionSendsLaunchEvents = true
        configuration.isDiscretionary = false
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        return URLSession(configuration: configuration, delegate: self, delegateQueue: .main)
    }()

    func connect() { _ = session }

    func queuedCaptureIDs() async -> Set<UUID> {
        let tasks = await session.allTasks
        return Set(tasks.compactMap { task in
            guard let description = task.taskDescription else { return nil }
            return QueuedCapture(stem: description)?.capture.id
        })
    }

    func enqueue(_ request: URLRequest, file: URL, record: QueuedCapture, earliestBeginDate: Date?) {
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = record.stem
        task.earliestBeginDate = earliestBeginDate
        task.resume()
    }

    nonisolated func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        MainActor.assumeIsolated {
            let id = dataTask.taskIdentifier
            switch replies[id] ?? .body(Data()) {
            case .oversized:
                return
            case .body(var body):
                if body.count + data.count > Self.maxReplyBytes {
                    replies[id] = .oversized
                } else {
                    body.append(data)
                    replies[id] = .body(body)
                }
            }
        }
    }

    nonisolated func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: (any Error)?) {
        MainActor.assumeIsolated {
            let reply = replies.removeValue(forKey: task.taskIdentifier) ?? .body(Data())
            guard let description = task.taskDescription, let record = QueuedCapture(stem: description) else { return }
            if error != nil {
                completed?(record, .transportFailure)
            } else if let response = task.response as? HTTPURLResponse {
                let body: Data
                switch reply {
                case .body(let data): body = data
                case .oversized: body = Data()
                }
                completed?(record, .http(statusCode: response.statusCode, body: body))
            } else {
                completed?(record, .noResponse)
            }
        }
    }

    nonisolated func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        MainActor.assumeIsolated { finishedEvents?() }
    }
}
