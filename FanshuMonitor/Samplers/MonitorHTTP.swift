import Foundation

// Authenticated monitoring requests must not follow a redirect, even within a LAN.
nonisolated final class MonitorHTTP: NSObject, URLSessionTaskDelegate {
    func urlSession(
        _ session: URLSession, task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) { completionHandler(nil) }

    @concurrent static func read(
        _ request: URLRequest, session: URLSession, maxLength: Int
    ) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        let (bytes, response) = try await session.bytes(for: request, delegate: MonitorHTTP())
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        guard http.statusCode == 200, maxLength > 0 else { return (Data(), http) }
        guard http.expectedContentLength <= maxLength else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        if http.expectedContentLength > 0 { data.reserveCapacity(Int(http.expectedContentLength)) }
        for try await byte in bytes {
            guard data.count < maxLength else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        return (data, http)
    }
}
