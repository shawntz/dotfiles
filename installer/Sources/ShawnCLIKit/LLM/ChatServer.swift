import Foundation
import Network

/// A request as the chat page sends it.
struct ChatRequest: Equatable {
    var method: String
    var path: String
    var headers: [String: String]
    var body: Data

    /// Reads one request from the start of `data`. Nil while it is incomplete; `.failure` when it cannot be one.
    static func parse(_ data: Data) -> Result<ChatRequest, ChatServerError>? {
        guard let end = data.range(of: Data("\r\n\r\n".utf8)) else {
            return data.count > 64 * 1024 ? .failure(ChatServerError(status: 431, "the request headers are too long")) : nil
        }
        let head = String(decoding: data[data.startIndex..<end.lowerBound], as: UTF8.self)
        var lines = head.components(separatedBy: "\r\n")
        let parts = lines.removeFirst().split(separator: " ")
        guard parts.count == 3, parts[2].hasPrefix("HTTP/1.") else { return .failure(ChatServerError(status: 400, "this is not an HTTP request")) }
        var headers: [String: String] = [:]
        for line in lines {
            guard let colon = line.firstIndex(of: ":") else { continue }
            headers[line[..<colon].trimmingCharacters(in: .whitespaces).lowercased()] = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
        }
        let length = Int(headers["content-length"] ?? "0") ?? -1
        guard length >= 0, length <= 16 << 20 else { return .failure(ChatServerError(status: 413, "the request is too large")) }
        let bodyStart = end.upperBound
        guard data.count - (bodyStart - data.startIndex) >= length else { return nil }
        return .success(ChatRequest(method: String(parts[0]), path: String(parts[1]), headers: headers,
                                    body: Data(data[bodyStart..<(bodyStart + length)])))
    }
}

struct ChatServerError: Error, Equatable {
    let status: Int
    let message: String
    init(status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

/// What the page needs to know about the model, from `GET /info`.
struct ChatInfo: Codable, Equatable {
    var model: String
    var apiModel: String
    var backend: String
    var context: Int?
    var maxOutput: Int?
}

/// Serves the chat page on 127.0.0.1 and passes its requests on to the model's server.
///
/// The model's server then needs no browser access of its own (CORS), and the page cannot reach anything else.
/// Requests must name this server in `Host`, and in `Origin` when they have one, so another web page open in the
/// browser cannot use it, even through a DNS name that points at 127.0.0.1.
final class ChatServer: @unchecked Sendable {
    let page: Data
    let info: ChatInfo
    /// Such as `http://127.0.0.1:8080/v1`.
    let upstream: URL
    private let queue = DispatchQueue(label: "shawn.llm.chat")
    private var listener: NWListener?
    private(set) var port: Int = 0

    init(page: Data, info: ChatInfo, upstream: URL) {
        self.page = page
        self.info = info
        self.upstream = upstream
    }

    /// Starts listening and returns the port, or what went wrong. Port 0 picks a free one.
    func start(port wanted: Int) async -> Result<Int, ChatServerError> {
        let parameters = NWParameters.tcp
        parameters.allowLocalEndpointReuse = true
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(wanted)) ?? .any)
        let listener: NWListener
        do { listener = try NWListener(using: parameters) } catch {
            return .failure(ChatServerError(status: 0, "could not listen on port \(wanted): \(error)"))
        }
        self.listener = listener
        listener.newConnectionHandler = { [weak self] connection in self?.accept(connection) }
        return await withCheckedContinuation { continuation in
            let once = Once()
            listener.stateUpdateHandler = { [weak self] state in
                switch state {
                case .ready:
                    let port = Int(listener.port?.rawValue ?? 0)
                    self?.port = port
                    once.run { continuation.resume(returning: .success(port)) }
                case .failed(let error):
                    once.run { continuation.resume(returning: .failure(ChatServerError(status: 0, "could not listen on port \(wanted): \(error.localizedDescription)"))) }
                case .cancelled:
                    once.run { continuation.resume(returning: .failure(ChatServerError(status: 0, "stopped before it started"))) }
                default: break
                }
            }
            listener.start(queue: queue)
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
    }

    // MARK: Connections

    private func accept(_ connection: NWConnection) {
        connection.start(queue: queue)
        receive(on: connection, buffer: Data())
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 256 * 1024) { [weak self] data, _, isComplete, error in
            guard let self else { return connection.cancel() }
            var buffer = buffer
            if let data { buffer.append(data) }
            switch ChatRequest.parse(buffer) {
            case .success(let request)?: self.handle(request, on: connection)
            case .failure(let problem)?: self.respond(connection, problem.status, type: "text/plain; charset=utf-8", Data((problem.message + "\n").utf8))
            case nil:
                if isComplete || error != nil { connection.cancel() } else { self.receive(on: connection, buffer: buffer) }
            }
        }
    }

    /// Nil when the request may go on; otherwise why not.
    func refusal(_ request: ChatRequest) -> ChatServerError? {
        let hosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.headers["host"], hosts.contains(host.lowercased()) else {
            return ChatServerError(status: 403, "this server answers only to http://127.0.0.1:\(port)")
        }
        if let origin = request.headers["origin"], !hosts.map({ "http://" + $0 }).contains(origin.lowercased()) {
            return ChatServerError(status: 403, "requests from \(origin) are not allowed")
        }
        return nil
    }

    private func handle(_ request: ChatRequest, on connection: NWConnection) {
        if let refusal = refusal(request) {
            return respond(connection, refusal.status, type: "text/plain; charset=utf-8", Data((refusal.message + "\n").utf8))
        }
        let path = request.path.split(separator: "?", maxSplits: 1).first.map(String.init) ?? request.path
        switch (request.method, path) {
        case ("GET", "/"), ("GET", "/index.html"):
            respond(connection, 200, type: "text/html; charset=utf-8", page, extra: [
                // The page may talk only to this server, and loads nothing from anywhere.
                "Content-Security-Policy": "default-src 'none'; script-src 'unsafe-inline'; style-src 'unsafe-inline'; connect-src 'self'; img-src data:; base-uri 'none'; form-action 'none'",
            ])
        case ("GET", "/info"):
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            respond(connection, 200, type: "application/json", (try? encoder.encode(info)) ?? Data("{}".utf8))
        case ("POST", "/v1/chat/completions"):
            forward(request, to: connection)
        case (_, "/"), (_, "/info"), (_, "/v1/chat/completions"):
            respond(connection, 405, type: "text/plain; charset=utf-8", Data("not allowed\n".utf8))
        default:
            respond(connection, 404, type: "text/plain; charset=utf-8", Data("not found\n".utf8))
        }
    }

    private func respond(_ connection: NWConnection, _ status: Int, type: String, _ body: Data, extra: [String: String] = [:]) {
        var head = "HTTP/1.1 \(status) \(Self.reason(status))\r\nContent-Type: \(type)\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        for (name, value) in extra.sorted(by: { $0.key < $1.key }) { head += "\(name): \(value)\r\n" }
        connection.send(content: Data((head + "\r\n").utf8) + body, isComplete: true, completion: .contentProcessed { _ in connection.cancel() })
    }

    static func reason(_ status: Int) -> String {
        let reasons = [200: "OK", 400: "Bad Request", 403: "Forbidden", 404: "Not Found", 405: "Method Not Allowed", 413: "Payload Too Large",
                       431: "Request Header Fields Too Large", 500: "Internal Server Error", 502: "Bad Gateway", 503: "Service Unavailable"]
        return reasons[status] ?? "Status \(status)"
    }

    // MARK: Passing requests on

    private func forward(_ request: ChatRequest, to connection: NWConnection) {
        var outgoing = URLRequest(url: upstream.appendingPathComponent("chat/completions"), cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 600)
        outgoing.httpMethod = "POST"
        outgoing.httpBody = request.body
        outgoing.setValue("application/json", forHTTPHeaderField: "Content-Type")
        let relay = Relay(connection: connection)
        let configuration = URLSessionConfiguration.ephemeral
        configuration.connectionProxyDictionary = [:]
        configuration.timeoutIntervalForResource = 24 * 3600
        let session = URLSession(configuration: configuration, delegate: relay, delegateQueue: nil)
        let task = session.dataTask(with: outgoing)
        // A closed page stops the reply, which stops the model generating it.
        connection.stateUpdateHandler = { state in
            switch state {
            case .cancelled, .failed: task.cancel()
            default: break
            }
        }
        task.resume()
        session.finishTasksAndInvalidate()
    }

    /// Copies the model's answer to the page as it arrives.
    private final class Relay: NSObject, URLSessionDataDelegate, @unchecked Sendable {
        let connection: NWConnection
        private var started = false

        init(connection: NWConnection) {
            self.connection = connection
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse,
                        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
            let http = response as? HTTPURLResponse
            let status = http?.statusCode ?? 502
            let type = http?.value(forHTTPHeaderField: "Content-Type") ?? "text/event-stream"
            started = true
            // No length: the answer ends when the connection closes.
            let head = "HTTP/1.1 \(status) \(ChatServer.reason(status))\r\nContent-Type: \(type)\r\nCache-Control: no-store\r\nConnection: close\r\n\r\n"
            connection.send(content: Data(head.utf8), completion: .contentProcessed { _ in })
            completionHandler(.allow)
        }

        func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
            connection.send(content: data, completion: .contentProcessed { _ in })
        }

        func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
            if !started {
                let message = "the model's server did not answer: \(error?.localizedDescription ?? "no reply")\n"
                let head = "HTTP/1.1 502 Bad Gateway\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(message.utf8.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data((head + message).utf8), isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
                return
            }
            connection.send(content: nil, isComplete: true, completion: .contentProcessed { [connection] _ in connection.cancel() })
        }
    }
}

/// Runs a closure at most once, from any thread.
private final class Once: @unchecked Sendable {
    private let lock = NSLock()
    private var done = false

    func run(_ body: () -> Void) {
        lock.lock()
        let first = !done
        done = true
        lock.unlock()
        if first { body() }
    }
}
