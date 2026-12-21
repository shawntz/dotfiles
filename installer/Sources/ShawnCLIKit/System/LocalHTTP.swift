import Foundation

/// Requests to a server on this Mac, or on another Mac on the tailnet. Tests substitute a fake.
protocol LocalHTTP: Sendable {
    /// The status and body, or nil when nothing answered within `timeout`.
    func send(_ method: String, _ url: URL, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)?

    /// POSTs `body` and reads the answer line by line as it arrives, for timing a streamed reply. Nil when nothing
    /// answered within `timeout`, which also limits each wait between lines.
    func stream(_ url: URL, body: Data, timeout: TimeInterval) async -> (status: Int, lines: [StreamedLine])?
}

/// A line of a streamed answer and when it arrived, in seconds after the request was sent.
struct StreamedLine: Equatable, Sendable {
    let text: String
    let elapsed: TimeInterval
}

extension LocalHTTP {
    func get(_ url: URL, timeout: TimeInterval = 2) async -> (status: Int, body: Data)? {
        await send("GET", url, body: nil, timeout: timeout)
    }

    func post(_ url: URL, json: [String: Any], timeout: TimeInterval) async -> (status: Int, body: Data)? {
        guard let body = try? JSONSerialization.data(withJSONObject: json, options: [.sortedKeys]) else { return nil }
        return await send("POST", url, body: body, timeout: timeout)
    }
}

struct SystemLocalHTTP: LocalHTTP {
    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        // A proxy set for the network has no business between this Mac and itself, or the Macs on the tailnet.
        configuration.connectionProxyDictionary = [:]
        // The first answer waits for the model to load, which can take minutes.
        configuration.timeoutIntervalForResource = 24 * 3600
        return URLSession(configuration: configuration)
    }()

    func send(_ method: String, _ url: URL, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = method
        request.httpBody = body
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        guard let (data, response) = try? await Self.session.data(for: request), let http = response as? HTTPURLResponse else { return nil }
        return (http.statusCode, data)
    }

    func stream(_ url: URL, body: Data, timeout: TimeInterval) async -> (status: Int, lines: [StreamedLine])? {
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        // A monotonic clock, so a change of the wall clock cannot bend a measurement.
        let start = ContinuousClock.now
        guard let (bytes, response) = try? await Self.session.bytes(for: request), let http = response as? HTTPURLResponse else { return nil }
        var lines: [StreamedLine] = []
        do {
            for try await line in bytes.lines {
                let elapsed = ContinuousClock.now - start
                lines.append(StreamedLine(text: line, elapsed: Double(elapsed.components.seconds) + Double(elapsed.components.attoseconds) / 1e18))
            }
        } catch {
            // What arrived before the connection broke still says something; the caller sees no end marker.
        }
        return (http.statusCode, lines)
    }
}
