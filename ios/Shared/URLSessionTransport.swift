import Core
import Foundation

/// Foreground HTTPS upload with the system's default certificate validation:
/// no ATS exception, no custom trust handling, no background session.
struct URLSessionTransport: DeliveryTransport {
    private let session: URLSession

    init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.waitsForConnectivity = false
        // The receiver replies only after transcription and publication.
        configuration.timeoutIntervalForRequest = 300
        configuration.timeoutIntervalForResource = 600
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        session = URLSession(configuration: configuration)
    }

    func upload(_ request: URLRequest, body: Data) async throws -> (statusCode: Int, body: Data) {
        let (data, response) = try await session.upload(for: request, from: body)
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        return (http.statusCode, data)
    }
}
