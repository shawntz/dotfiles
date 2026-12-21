import Foundation
import XCTest
@testable import ShawnCLIKit

final class ChatServerTests: XCTestCase {
    func testParsesARequestOnlyOnceItIsComplete() {
        let head = "POST /v1/chat/completions HTTP/1.1\r\nHost: 127.0.0.1:9\r\nContent-Length: 7\r\n\r\n"
        XCTAssertNil(ChatRequest.parse(Data("POST / HTTP/1.1\r\nHost: x".utf8)))
        XCTAssertNil(ChatRequest.parse(Data((head + "{\"a\"").utf8)))
        XCTAssertEqual(try ChatRequest.parse(Data((head + "{\"a\":1}").utf8))?.get(),
                       ChatRequest(method: "POST", path: "/v1/chat/completions", headers: ["host": "127.0.0.1:9", "content-length": "7"], body: Data("{\"a\":1}".utf8)))
        XCTAssertEqual(ChatRequest.parse(Data("hello there\r\n\r\n".utf8)), .failure(ChatServerError(status: 400, "this is not an HTTP request")))
        XCTAssertEqual(ChatRequest.parse(Data("POST / HTTP/1.1\r\nContent-Length: 999999999\r\n\r\n".utf8)), .failure(ChatServerError(status: 413, "the request is too large")))
    }

    func testOnlyThisServersOwnPagesMayUseIt() async throws {
        let server = ChatServer(page: Data("<p>hi</p>".utf8), info: ChatInfo(model: "small", apiModel: "default_model", backend: "mlx_lm.server", context: 8192, maxOutput: 512),
                                upstream: URL(string: "http://127.0.0.1:9/v1")!)
        let port = try await server.start(port: 0).get()
        defer { server.stop() }
        func request(_ path: String, method: String = "GET", headers: [String: String] = [:]) async throws -> (Int, String, HTTPURLResponse) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.httpMethod = method
            for (name, value) in headers { request.setValue(value, forHTTPHeaderField: name) }
            if method == "POST" { request.httpBody = Data("{}".utf8) }
            let (data, response) = try await URLSession(configuration: .ephemeral).data(for: request)
            let http = response as! HTTPURLResponse
            return (http.statusCode, String(decoding: data, as: UTF8.self), http)
        }
        let page = try await request("/")
        XCTAssertEqual(page.0, 200)
        XCTAssertEqual(page.1, "<p>hi</p>")
        XCTAssertTrue(page.2.value(forHTTPHeaderField: "Content-Security-Policy")?.contains("connect-src 'self'") == true)
        let info = try await request("/info")
        XCTAssertEqual(info.1, #"{"apiModel":"default_model","backend":"mlx_lm.server","context":8192,"maxOutput":512,"model":"small"}"#)
        let foreign = try await request("/v1/chat/completions", method: "POST", headers: ["Origin": "https://example.com"])
        XCTAssertEqual(foreign.0, 403)
        XCTAssertEqual(foreign.1, "requests from https://example.com are not allowed\n")
        let rebound = try await request("/info", headers: ["Host": "attacker.example:\(port)"])
        XCTAssertEqual(rebound.0, 403)
        let missing = try await request("/elsewhere")
        XCTAssertEqual(missing.0, 404)
        let unreachable = try await request("/v1/chat/completions", method: "POST", headers: ["Origin": "http://127.0.0.1:\(port)"])
        XCTAssertEqual(unreachable.0, 502, "nothing listens on port 9")
        XCTAssertTrue(unreachable.1.hasPrefix("the model's server did not answer"), unreachable.1)
    }
}
