import Foundation

/// Requests to a server on this Mac. Tests substitute a fake.
protocol LocalHTTP: Sendable {
    /// The status and body, or nil when nothing answered within `timeout`.
    func send(_ method: String, _ url: URL, body: Data?, timeout: TimeInterval) async -> (status: Int, body: Data)?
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
        // A proxy set for the network has no business between this Mac and itself.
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
}
